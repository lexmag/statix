defmodule Statix.ConnTracker do
  @moduledoc false

  use GenServer

  alias Statix.Conn

  require Logger

  @backoff_steps [1_000, 5_000, 30_000, 60_000, 120_000, 300_000]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    table =
      :ets.new(:statix_conn_tracker, [:set, :protected, :named_table, read_concurrency: true])

    {:ok, %{table: table, unhealthy: %{}, conn_templates: %{}}}
  end

  @spec set(key :: term(), connections :: [Conn.t()], opts :: keyword()) :: :ok
  def set(key, connections, opts \\ []) do
    GenServer.call(__MODULE__, {:set, key, connections, opts})
  end

  @spec get(key :: term()) :: {:ok, Conn.t()} | {:error, :not_found}
  def get(key) do
    case :ets.lookup(:statix_conn_tracker, key) do
      [{^key, connections}] ->
        random_connection = Enum.random(connections)
        {:ok, random_connection}

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Check if a path is marked unhealthy. Lock-free ETS read for hot path.
  """
  @spec unhealthy?(key :: term()) :: boolean()
  def unhealthy?(key) do
    :ets.lookup(:statix_conn_tracker, {:unhealthy, key}) != []
  end

  @doc """
  Report a send error for the given path. Non-blocking cast.
  If path is not yet unhealthy, marks it and starts the health-check loop.
  If already unhealthy, increments the lost metric count.
  """
  @spec report_send_error(key :: term()) :: :ok
  def report_send_error(key) do
    GenServer.cast(__MODULE__, {:report_send_error, key})
  end

  @impl true
  def handle_call({:set, key, connections, opts}, _from, state) do
    # Close old connections before replacing them
    case :ets.lookup(state.table, key) do
      [{^key, old_connections}] ->
        close_connections(old_connections)

      [] ->
        :ok
    end

    :ets.insert(state.table, {key, connections})

    # Store conn_template if provided
    conn_templates =
      case Keyword.fetch(opts, :conn_template) do
        {:ok, template} -> Map.put(state.conn_templates, key, template)
        :error -> state.conn_templates
      end

    {:reply, :ok, %{state | conn_templates: conn_templates}}
  end

  @impl true
  def handle_cast({:report_send_error, path}, state) do
    if Map.has_key?(state.unhealthy, path) do
      # Already unhealthy — just bump lost count
      state = update_in(state.unhealthy[path].lost_count, &(&1 + 1))
      {:noreply, state}
    else
      case Map.fetch(state.conn_templates, path) do
        {:ok, conn_template} ->
          # Mark as unhealthy, insert ETS sentinel, schedule first health-check
          :ets.insert(state.table, {{:unhealthy, path}, true})

          pool_size =
            case :ets.lookup(state.table, path) do
              [{^path, conns}] -> length(conns)
              [] -> 1
            end

          timer_ref = Process.send_after(self(), {:health_check, path}, backoff_ms(0))

          unhealthy_entry = %{
            backoff_index: 0,
            timer_ref: timer_ref,
            conn_template: conn_template,
            pool_size: pool_size,
            lost_count: 1
          }

          Logger.warning(
            "Statix: UDS path #{path} marked unhealthy, " <>
              "scheduling reconnect in #{backoff_ms(0)}ms"
          )

          {:noreply, put_in(state.unhealthy[path], unhealthy_entry)}

        :error ->
          # No template stored — can't reconnect. This shouldn't happen.
          Logger.error("Statix: UDS path #{path} has no conn_template, cannot reconnect")
          {:noreply, state}
      end
    end
  end

  @impl true
  def handle_info({:health_check, path}, state) do
    case Map.fetch(state.unhealthy, path) do
      {:ok, entry} ->
        attempt_reconnect(path, entry, state)

      :error ->
        # No longer unhealthy (race with successful set?)
        {:noreply, state}
    end
  end

  defp attempt_reconnect(path, entry, state) do
    # Close stale sockets
    case :ets.lookup(state.table, path) do
      [{^path, old_conns}] -> close_connections(old_conns)
      [] -> :ok
    end

    # Try to open pool_size new sockets
    results =
      Enum.map(1..entry.pool_size, fn _ ->
        Conn.safe_open(entry.conn_template)
      end)

    case Enum.split_with(results, &match?({:ok, _}, &1)) do
      {successes, []} when successes != [] ->
        # All succeeded
        connections = Enum.map(successes, fn {:ok, conn} -> conn end)
        :ets.insert(state.table, {path, connections})
        :ets.delete(state.table, {:unhealthy, path})

        Logger.info(
          "Statix: reconnected UDS path #{path} " <>
            "after losing #{entry.lost_count} metric(s)"
        )

        {:noreply, %{state | unhealthy: Map.delete(state.unhealthy, path)}}

      {partial_successes, _failures} ->
        # Some or all failed — close any partially opened sockets
        partial_successes
        |> Enum.map(fn {:ok, conn} -> conn end)
        |> close_connections()

        next_index = min(entry.backoff_index + 1, length(@backoff_steps) - 1)
        delay = backoff_ms(next_index)
        timer_ref = Process.send_after(self(), {:health_check, path}, delay)

        Logger.warning(
          "Statix: reconnect failed for UDS path #{path}, " <>
            "#{entry.lost_count} metric(s) lost so far, retrying in #{delay}ms"
        )

        updated_entry = %{entry | backoff_index: next_index, timer_ref: timer_ref}
        {:noreply, put_in(state.unhealthy[path], updated_entry)}
    end
  end

  @impl true
  def terminate(_reason, %{table: table}) do
    :ets.foldl(
      fn
        {{:unhealthy, _}, _}, acc ->
          acc

        {_path, connections}, acc ->
          close_connections(connections)
          acc
      end,
      nil,
      table
    )

    :ok
  end

  defp close_connections(connections) do
    Enum.each(connections, fn conn ->
      if conn.transport == :uds do
        case conn.sock do
          {:"$socket", _ref} -> :socket.close(conn.sock)
          _ -> :ok
        end
      end
    end)
  end

  defp backoff_ms(index) do
    Enum.at(@backoff_steps, index, List.last(@backoff_steps))
  end
end
