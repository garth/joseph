defmodule Joseph.Push.Slots do
  @moduledoc """
  How many pushes the server sends at once, whoever sends them: eight
  (`@limit`), for the notices of logins and every other notification
  together. A send waits here for a slot, and its time limit begins when
  it has one, so a send that waited behind slow ones still has the whole
  of its time. Each holder gives its slot back within its own time limit,
  so the wait ends.

  A slot is held by a process, and is free again when that process ends,
  however it ends.
  """

  use GenServer

  @limit 8

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, Keyword.get(opts, :limit, @limit),
      name: Keyword.get(opts, :name, __MODULE__)
    )
  end

  @doc """
  Runs `fun` in a slot, once one is free, and stops it if it has not
  finished `within` milliseconds after it began. Returns `{:ok, result}`,
  or `{:exit, reason}` when it was stopped or failed, `:timeout` for one
  that ran out of time.
  """
  def run(fun, within, server \\ __MODULE__) do
    slot = GenServer.call(server, :take, :infinity)

    try do
      # Linked, so that it ends if the process that waits for it is
      # stopped.
      task = Task.async(fun)

      case Task.yield(task, within) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} -> {:ok, result}
        {:exit, reason} -> {:exit, reason}
        nil -> {:exit, :timeout}
      end
    after
      GenServer.cast(server, {:give, slot})
    end
  end

  @doc "How many slots are held now."
  def held(server \\ __MODULE__), do: GenServer.call(server, :held)

  @impl true
  def init(limit), do: {:ok, %{limit: limit, held: %{}, waiting: :queue.new()}}

  @impl true
  def handle_call(:take, {pid, _} = from, state) do
    monitor = Process.monitor(pid)

    if map_size(state.held) < state.limit do
      {:reply, monitor, %{state | held: Map.put(state.held, monitor, pid)}}
    else
      {:noreply, %{state | waiting: :queue.in({from, monitor}, state.waiting)}}
    end
  end

  def handle_call(:held, _from, state), do: {:reply, map_size(state.held), state}

  @impl true
  def handle_cast({:give, monitor}, state) do
    Process.demonitor(monitor, [:flush])
    {:noreply, free(state, monitor)}
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    if is_map_key(state.held, monitor) do
      {:noreply, free(state, monitor)}
    else
      # One that gave up waiting.
      waiting = :queue.filter(fn {_from, m} -> m != monitor end, state.waiting)
      {:noreply, %{state | waiting: waiting}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A slot this process does not know, given back after it restarted, is
  # not handed on.
  defp free(state, monitor) when not is_map_key(state.held, monitor), do: state

  defp free(state, monitor) do
    state = %{state | held: Map.delete(state.held, monitor)}

    case :queue.out(state.waiting) do
      {{:value, {{pid, _} = from, next}}, waiting} ->
        GenServer.reply(from, next)
        %{state | held: Map.put(state.held, next, pid), waiting: waiting}

      {:empty, _} ->
        state
    end
  end
end
