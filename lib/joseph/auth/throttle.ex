defmodule Joseph.Auth.Throttle do
  @moduledoc """
  Slows down guesses at the password and at the login code. The first five
  tries in a row are free. The fifth wrong one starts a wait of 30 seconds,
  and each further wrong one doubles the wait, up to an hour. Nobody can
  try anything while a wait runs.

  Every try takes a ticket with `reserve/1` before the secret is checked,
  and the ticket counts as a wrong guess from that moment. Taking a ticket
  is one call to this process, so tries are counted one at a time however
  many arrive together: twenty guesses sent at once get five tickets and
  fifteen waits, even though each check takes a slow hash.

  How a try ends:

    * Wrong: `finished/1`. Nothing changes, because the ticket was already
      counted.
    * Right: `succeeded/1`. The count goes back to the number of other
      tries still being checked, which have taken tickets of their own and
      may yet turn out wrong. A guess that is in flight while the user logs
      in is not forgiven.
    * Raised, timed out, or the caller died: the ticket stays counted. A
      try that never says how it ended is a wrong guess, so an attacker
      cannot win a try back by making the check fail.

  There is one user, so one count covers every caller, whatever address a
  request comes from. Nothing here reads the client's address, so a forged
  `X-Forwarded-For` header changes nothing.

  The count is kept in memory. It is copied to `:persistent_term` at each
  change, so a crash of this process and its restart by the supervisor
  carry the count on; tries in flight at the crash keep their ticket
  counted. A restart of the server starts the count again, at zero.
  """

  use GenServer

  @free_attempts 5
  @first_wait 30
  @longest_wait 3600
  # 30 * 2^7 is past the longest wait, so the exponent never needs to grow further.
  @top_exponent 7

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, name, name: name)
  end

  @doc """
  Takes a ticket for one try. Returns `{:ok, ticket}`, which has already
  been counted as a wrong guess, or `{:wait, seconds}` while tries are held
  off. Options: `:server` (this module's process by default) and `:now`.
  """
  def reserve(opts \\ []) do
    GenServer.call(server(opts), {:reserve, now(opts)})
  end

  @doc "Ends a try that did not log in. The ticket stays counted."
  def finished(ticket, opts \\ []) do
    GenServer.call(server(opts), {:finished, ticket})
  catch
    # The ticket was counted when it was taken. A throttle that has gone
    # away and come back no longer knows it, which comes to the same thing.
    :exit, _reason -> :ok
  end

  @doc """
  Ends a try that logged in. The count goes back to the tries still being
  checked; see the module's documentation.
  """
  def succeeded(ticket, opts \\ []) do
    GenServer.call(server(opts), {:succeeded, ticket})
  catch
    # Leaving the count where it was holds the user off too, which is the
    # safe side to fail on.
    :exit, _reason -> :ok
  end

  @doc "Clears the count. For tests, and for anything else that has proved who the user is."
  def reset(opts \\ []), do: GenServer.call(server(opts), :reset)

  @doc false
  def state(opts \\ []), do: GenServer.call(server(opts), :state)

  defp server(opts), do: Keyword.get(opts, :server, __MODULE__)
  defp now(opts), do: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

  ## Server

  @impl true
  def init(name) do
    {failures, until} = :persistent_term.get(key(name), {0, nil})
    {:ok, %{name: name, failures: failures, until: until, pending: %{}}}
  end

  @impl true
  def handle_call({:reserve, now}, {pid, _tag}, state) do
    case wait(state, now) do
      0 ->
        failures = state.failures + 1
        ticket = make_ref()
        pending = Map.put(state.pending, ticket, Process.monitor(pid))

        state =
          save(%{state | failures: failures, until: lockout(failures, now), pending: pending})

        {:reply, {:ok, ticket}, state}

      seconds ->
        {:reply, {:wait, seconds}, state}
    end
  end

  def handle_call({:finished, ticket}, _from, state) do
    {:reply, :ok, drop(state, ticket)}
  end

  def handle_call({:succeeded, ticket}, _from, state) do
    state = drop(state, ticket)
    failures = map_size(state.pending)
    until = if failures >= @free_attempts, do: state.until
    {:reply, :ok, save(%{state | failures: failures, until: until})}
  end

  def handle_call(:reset, _from, state) do
    {:reply, :ok, save(%{state | failures: 0, until: nil})}
  end

  def handle_call(:state, _from, state) do
    {:reply, %{failures: state.failures, until: state.until, pending: map_size(state.pending)},
     state}
  end

  # The caller died before saying how its try ended: it stays counted.
  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    pending = Map.reject(state.pending, fn {_ticket, ref} -> ref == monitor end)
    {:noreply, %{state | pending: pending}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp drop(state, ticket) do
    case Map.pop(state.pending, ticket) do
      {nil, _pending} ->
        state

      {monitor, pending} ->
        Process.demonitor(monitor, [:flush])
        %{state | pending: pending}
    end
  end

  defp wait(%{until: nil}, _now), do: 0

  # Rounded up, so that a wait with half a second left is not let through.
  defp wait(%{until: until}, now) do
    milliseconds = DateTime.diff(until, now, :millisecond)
    if milliseconds > 0, do: div(milliseconds + 999, 1000), else: 0
  end

  defp lockout(failures, _now) when failures < @free_attempts, do: nil

  defp lockout(failures, now) do
    exponent = min(failures - @free_attempts, @top_exponent)
    DateTime.add(now, min(@first_wait * Integer.pow(2, exponent), @longest_wait))
  end

  # Copying the count costs a global garbage collection, so it is done only
  # when the count changes, which the throttle itself keeps rare.
  defp save(state) do
    key = key(state.name)
    value = {state.failures, state.until}
    if :persistent_term.get(key, {0, nil}) != value, do: :persistent_term.put(key, value)
    state
  end

  defp key(name), do: {__MODULE__, name}
end
