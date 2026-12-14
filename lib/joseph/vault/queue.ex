defmodule Joseph.Vault.Queue do
  @moduledoc """
  The order in which writers take a vault folder's lock
  (`Joseph.Vault.locked/3`): first come, first served, and within a time
  limit.

  `:global`, which holds the lock itself, keeps no queue. A writer that
  finds the lock taken sleeps for a random time, up to eight seconds, and
  tries again, so a writer could wait seconds after the lock was let go,
  and a later one could take it first. This process hands out turns in
  the order they were asked for, and the next writer's turn comes as soon
  as the one before is done or has gone.

  A turn is not the lock. The writer whose turn it is still takes the
  lock from `:global`, which it then finds free, so two writers never
  hold a folder at once even if this process stops, forgets the turns it
  had given, and is started again: until it is, `locked/3` takes the lock
  without a turn.

  A writer asks with a time limit, or `:infinity`. One whose turn has not
  come within it is told so (`{:error, :timeout}`) and leaves the queue.
  One that ends, holding its turn or waiting for it, is taken out.
  """

  use GenServer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Waits for a turn at `folder`, at most `timeout` milliseconds (or
  `:infinity`): `{:ok, ticket}`, which `done/1` hands back,
  `{:error, :timeout}`, or `:unavailable` while this process is not
  running.
  """
  def wait(folder, timeout) do
    ticket = make_ref()

    if Process.whereis(__MODULE__) do
      try do
        GenServer.call(__MODULE__, {:wait, folder, ticket, timeout}, call_timeout(timeout))
      catch
        # The answer is sent at `timeout`, so this is a process too busy
        # to send it: the turn is given back in case it came meanwhile.
        :exit, {:timeout, _} ->
          done(ticket)
          {:error, :timeout}

        :exit, _reason ->
          :unavailable
      end
    else
      :unavailable
    end
  end

  @doc "Hands back a turn `wait/2` gave, so that the next writer's comes."
  def done(ticket), do: GenServer.cast(__MODULE__, {:done, ticket})

  @doc "The writers holding a turn or waiting for one, by folder, for tests."
  def lines, do: GenServer.call(__MODULE__, :lines)

  defp call_timeout(:infinity), do: :infinity
  defp call_timeout(timeout), do: max(timeout, 0) + 1_000

  @impl true
  def init(_opts), do: {:ok, %{lines: %{}, tickets: %{}}}

  @impl true
  def handle_call({:wait, folder, ticket, timeout}, {pid, _tag} = from, state) do
    timer =
      if timeout == :infinity,
        do: nil,
        else: Process.send_after(self(), {:expire, ticket}, max(timeout, 0))

    entry = %{folder: folder, from: from, monitor: Process.monitor(pid), timer: timer}
    line = Map.get(state.lines, folder, %{holder: nil, waiting: :queue.new()})

    state = %{
      state
      | tickets: Map.put(state.tickets, ticket, entry),
        lines: Map.put(state.lines, folder, %{line | waiting: :queue.in(ticket, line.waiting)})
    }

    {:noreply, advance(state, folder)}
  end

  def handle_call(:lines, _from, state) do
    lines =
      Map.new(state.lines, fn {folder, line} ->
        {folder, %{holder: line.holder != nil, waiting: :queue.len(line.waiting)}}
      end)

    {:reply, lines, state}
  end

  @impl true
  def handle_cast({:done, ticket}, state), do: {:noreply, drop(state, ticket)}

  @impl true
  def handle_info({:expire, ticket}, state) do
    case state.tickets[ticket] do
      # Still waiting: told so, and out of the queue.
      %{from: from} when from != nil ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, drop(state, ticket)}

      # Its turn came first, or it has gone.
      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.tickets, fn {_ticket, entry} -> entry.monitor == monitor end) do
      {ticket, _entry} -> {:noreply, drop(state, ticket)}
      nil -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Takes a ticket out wherever it is, and gives the next its turn.
  defp drop(state, ticket) do
    case Map.pop(state.tickets, ticket) do
      {nil, _tickets} ->
        state

      {entry, tickets} ->
        Process.demonitor(entry.monitor, [:flush])
        if entry.timer, do: Process.cancel_timer(entry.timer)
        line = state.lines[entry.folder]

        line =
          if line.holder == ticket,
            do: %{line | holder: nil},
            else: %{line | waiting: :queue.delete(ticket, line.waiting)}

        advance(
          %{state | tickets: tickets, lines: Map.put(state.lines, entry.folder, line)},
          entry.folder
        )
    end
  end

  # The first in the queue gets its turn when no one holds one.
  defp advance(state, folder) do
    case state.lines[folder] do
      %{holder: nil} = line ->
        case :queue.out(line.waiting) do
          {:empty, _waiting} ->
            %{state | lines: Map.delete(state.lines, folder)}

          {{:value, ticket}, waiting} ->
            entry = state.tickets[ticket]
            if entry.timer, do: Process.cancel_timer(entry.timer)
            GenServer.reply(entry.from, {:ok, ticket})

            %{
              state
              | tickets: Map.put(state.tickets, ticket, %{entry | from: nil, timer: nil}),
                lines: Map.put(state.lines, folder, %{holder: ticket, waiting: waiting})
            }
        end

      _held ->
        state
    end
  end
end
