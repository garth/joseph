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

  A ticket the throttle does not hold changes nothing, even with
  `succeeded/1`: the throttle cannot tell which guesses such a ticket
  stands for, so it forgives none of them.

  When the throttle does not answer `reserve/1` in time, the try is refused
  with `{:error, :unavailable}` and its secret is not checked. The caller
  picks the ticket itself, so it can give back one that was handed out
  after it stopped waiting; a long-lived caller such as a LiveView would
  otherwise keep it in flight for as long as it lives.

  There is one user, so one count covers every caller, whatever address a
  request comes from. Nothing here reads the client's address, so a forged
  `X-Forwarded-For` header changes nothing.

  Waits are timed on the virtual machine's monotonic clock, read in this
  process, so a change to the system clock neither shortens nor lengthens
  one. The count, the end of the wait and the tickets in flight are copied
  to `:persistent_term` at each change, so a crash of this process and its
  restart by the supervisor carry them on, and the tickets taken before the
  crash still end as they would have. Both the copy and the monotonic clock
  belong to the running virtual machine, so the times in the copy stay
  meaningful for as long as the copy lasts. A restart of the server starts
  the count again, at zero.
  """

  use GenServer

  @free_attempts 5
  @first_wait 30
  @longest_wait 3600
  # 30 * 2^7 is past the longest wait, so the exponent never needs to grow further.
  @top_exponent 7
  @default_timeout 5_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    clock = Keyword.get(opts, :clock, &monotonic_milliseconds/0)
    GenServer.start_link(__MODULE__, {name, clock}, name: name)
  end

  @doc """
  Takes a ticket for one try. Returns `{:ok, ticket}`, which has already
  been counted as a wrong guess, `{:wait, seconds}` while tries are held
  off, or `{:error, :unavailable}` when the throttle does not answer.
  Options: `:server` (this module's process by default) and `:timeout`
  (`config :joseph, :throttle_timeout`, five seconds by default).
  """
  def reserve(opts \\ []) do
    server = server(opts)
    ticket = make_ref()

    try do
      GenServer.call(server, {:reserve, ticket}, timeout(opts))
    catch
      :exit, _reason ->
        # The throttle may have handed the ticket out after we stopped
        # waiting. It stays counted, and this gives it back so that it is
        # not held as in flight for as long as the caller lives.
        GenServer.cast(server, {:release, ticket})
        {:error, :unavailable}
    else
      :ok -> {:ok, ticket}
      {:wait, seconds} -> {:wait, seconds}
    end
  end

  @doc "Ends a try that did not log in. The ticket stays counted."
  def finished(ticket, opts \\ []) do
    GenServer.call(server(opts), {:finished, ticket}, timeout(opts))
  catch
    # The ticket was counted when it was taken, so leaving it is safe. A
    # call that timed out still reaches the throttle and ends the ticket.
    :exit, _reason -> :ok
  end

  @doc """
  Ends a try that logged in. The count goes back to the tries still being
  checked; see the module's documentation.
  """
  def succeeded(ticket, opts \\ []) do
    GenServer.call(server(opts), {:succeeded, ticket}, timeout(opts))
  catch
    # Leaving the count where it was holds the user off too, which is the
    # safe side to fail on.
    :exit, _reason -> :ok
  end

  # Clears the count. Tests only: nothing in the app may clear the count
  # except a right guess.
  @doc false
  def reset(opts \\ []), do: GenServer.call(server(opts), :reset)

  @doc false
  def state(opts \\ []), do: GenServer.call(server(opts), :state)

  defp server(opts), do: Keyword.get(opts, :server, __MODULE__)

  defp timeout(opts) do
    Keyword.get_lazy(opts, :timeout, fn ->
      Application.get_env(:joseph, :throttle_timeout, @default_timeout)
    end)
  end

  defp monotonic_milliseconds, do: System.monotonic_time(:millisecond)

  ## Server

  @impl true
  def init({name, clock}) do
    {failures, until, in_flight} =
      case :persistent_term.get(key(name), nil) do
        {failures, until, in_flight} -> {failures, until, in_flight}
        _ -> {0, nil, %{}}
      end

    # Tickets taken before a crash are watched again; a caller that has
    # died since sends its `:DOWN` at once.
    pending = Map.new(in_flight, fn {ticket, pid} -> {ticket, {pid, Process.monitor(pid)}} end)

    {:ok, %{name: name, clock: clock, failures: failures, until: until, pending: pending}}
  end

  @impl true
  def handle_call({:reserve, ticket}, {pid, _tag}, state) do
    now = state.clock.()

    case wait(state, now) do
      0 ->
        failures = state.failures + 1
        pending = Map.put(state.pending, ticket, {pid, Process.monitor(pid)})

        state =
          save(%{state | failures: failures, until: lockout(failures, now), pending: pending})

        {:reply, :ok, state}

      seconds ->
        {:reply, {:wait, seconds}, state}
    end
  end

  def handle_call({:finished, ticket}, _from, state) do
    {:reply, :ok, state |> drop(ticket) |> save()}
  end

  def handle_call({:succeeded, ticket}, _from, state) do
    if Map.has_key?(state.pending, ticket) do
      state = drop(state, ticket)
      failures = map_size(state.pending)
      until = if failures >= @free_attempts, do: state.until
      {:reply, :ok, save(%{state | failures: failures, until: until})}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call(:reset, _from, state) do
    {:reply, :ok, save(%{state | failures: 0, until: nil})}
  end

  def handle_call(:state, _from, state) do
    {:reply, %{failures: state.failures, until: state.until, pending: map_size(state.pending)},
     state}
  end

  @impl true
  def handle_cast({:release, ticket}, state) do
    {:noreply, state |> drop(ticket) |> save()}
  end

  # The caller died before saying how its try ended: it stays counted.
  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    pending = Map.reject(state.pending, fn {_ticket, {_pid, ref}} -> ref == monitor end)
    {:noreply, save(%{state | pending: pending})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp drop(state, ticket) do
    case Map.pop(state.pending, ticket) do
      {nil, _pending} ->
        state

      {{_pid, monitor}, pending} ->
        Process.demonitor(monitor, [:flush])
        %{state | pending: pending}
    end
  end

  defp wait(%{until: nil}, _now), do: 0

  # Rounded up, so that a wait with half a second left is not let through.
  defp wait(%{until: until}, now) do
    milliseconds = until - now
    if milliseconds > 0, do: div(milliseconds + 999, 1000), else: 0
  end

  defp lockout(failures, _now) when failures < @free_attempts, do: nil

  defp lockout(failures, now) do
    exponent = min(failures - @free_attempts, @top_exponent)
    now + min(@first_wait * Integer.pow(2, exponent), @longest_wait) * 1000
  end

  # Copying the state costs a global garbage collection, so it is done
  # only when the state changes, which the throttle itself keeps rare: at
  # most a few times for each try it lets through.
  defp save(state) do
    key = key(state.name)
    in_flight = Map.new(state.pending, fn {ticket, {pid, _monitor}} -> {ticket, pid} end)
    value = {state.failures, state.until, in_flight}
    if :persistent_term.get(key, nil) != value, do: :persistent_term.put(key, value)
    state
  end

  defp key(name), do: {__MODULE__, name}
end
