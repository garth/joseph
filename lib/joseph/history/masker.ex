defmodule Joseph.History.Masker do
  @moduledoc """
  Makes the masked copies of the events of Joseph's conversations
  (`Joseph.History.Masks`) as they are written.

  It hears every session's events (`Joseph.Sessions.subscribe_all/0`),
  and masks each one of Joseph's sessions of a type that gets a copy as
  soon as it is committed, in this process: never inside the session's
  own transaction, so that scanning holds no lock and a fault in it
  cannot reach the session. Each string is scanned in a process of its
  own with a deadline (`Joseph.Secrets`).

  A copy that could not be written (the database was busy, say), or that
  was written withholding a string for a reason another try may not
  repeat (`Joseph.History.Masks.retried/0`), is tried again after 1, 5 and
  30 seconds and 2 and 10 minutes (`:retry_backoff`); after that the
  sweep takes it up.

  At start, and then every `:sweep_every` (an hour), it sweeps for events
  with no copy of the current version, newest conversation first, one
  batch at a time so that new events are masked between batches. That
  fills in the history at the first boot after an upgrade, masks it again
  after the rules change, and catches anything missed while it was down.
  A step that fails is tried again after a pause, three times, and then
  the sweep passes over the rest of that conversation and goes on with
  the older ones, so one bad batch holds none of them up. A sweep that
  passed anything over, or left a copy unwritten, is incomplete, and the
  next one starts after `:retry_sweep` (a minute) instead of an hour.
  There is one sweep timer at most: a sweep asked for sooner replaces the
  one waiting, and a timer that was replaced is ignored if it still fires.

  Tests leave it off (`config :joseph, :history_masker, false`, which
  `enabled: true` overrides) and call `Joseph.History.Masks.sweep/1`;
  `sync/1` waits for it to catch up and says whether it did.
  """

  use GenServer

  require Logger

  alias Joseph.History.Masks
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Session}

  @batch 200

  @retry_backoff [1_000, 5_000, 30_000, 120_000, 600_000]
  @step_backoff [1_000, 2_000, 4_000]

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}

  @doc """
  Returns once the masker has handled every event sent to it before the
  call, and finished a sweep it was in the middle of. The answer is `:ok`
  when every event it handled has a copy, and `{:error, :incomplete}`
  when the last sweep passed part of the history over or a copy could not
  be written; it tries those again by itself.
  """
  def sync(timeout \\ 30_000), do: GenServer.call(__MODULE__, :sync, timeout)

  @impl true
  def init(opts) do
    config = Application.get_env(:joseph, :history_masker, [])

    case Keyword.get(opts, :enabled, config != false) do
      false ->
        :ignore

      true ->
        :ok = Sessions.subscribe_all()
        ref = make_ref()
        send(self(), {:sweep, ref})
        opts = Keyword.merge(if(config == false, do: [], else: config), opts)

        {:ok,
         %{
           every: Keyword.get(opts, :sweep_every, :timer.hours(1)),
           retry_sweep: Keyword.get(opts, :retry_sweep, :timer.minutes(1)),
           retry_backoff: Keyword.get(opts, :retry_backoff, @retry_backoff),
           step_backoff: Keyword.get(opts, :step_backoff, @step_backoff),
           # What writes the copies and takes a step of a sweep, which a
           # test replaces with one that fails.
           write: Keyword.get(opts, :write, &Masks.write/1),
           step: Keyword.get(opts, :step, &Masks.step/2),
           # What reads a session's kind, which a test replaces too.
           session_kind: Keyword.get(opts, :session_kind, &session_kind/1),
           # The one sweep timer, and the reference its message carries.
           sweep_ref: ref,
           sweep_timer: nil,
           cursor: nil,
           step_tries: 0,
           incomplete: false,
           last: :ok,
           kinds: %{},
           unwritten: MapSet.new(),
           waiting: []
         }}
    end
  end

  @impl true
  def handle_info({:session_event, %Event{} = event}, state) do
    if Masks.maskable?(event),
      do: {:noreply, live(event, 0, state)},
      else: {:noreply, state}
  end

  def handle_info({:retry, %Event{} = event, attempt}, state),
    do: {:noreply, live(event, attempt, state)}

  def handle_info({:sweep, ref}, %{sweep_ref: ref, cursor: nil} = state) do
    state = %{state | sweep_ref: nil, sweep_timer: nil}

    case guarded(&Masks.cursor/0, :error) do
      :error ->
        finish(%{state | incomplete: true})

      cursor ->
        send(self(), :step)
        {:noreply, %{state | cursor: cursor, step_tries: 0, incomplete: false}}
    end
  end

  # The timer fired during a sweep, whose end sets the next one.
  def handle_info({:sweep, ref}, %{sweep_ref: ref} = state),
    do: {:noreply, %{state | sweep_ref: nil, sweep_timer: nil}}

  # A timer that was replaced.
  def handle_info({:sweep, _ref}, state), do: {:noreply, state}

  def handle_info(:step, %{cursor: cursor} = state) when cursor != nil do
    case guarded(fn -> state.step.(cursor, @batch) end, :error) do
      {:more, cursor, _count, failed} ->
        send(self(), :step)

        {:noreply,
         %{state | cursor: cursor, step_tries: 0, incomplete: state.incomplete or failed > 0}}

      :done ->
        finish(state)

      :error ->
        case Enum.at(state.step_backoff, state.step_tries) do
          nil ->
            send(self(), :step)

            {:noreply, %{state | cursor: Masks.skip(cursor), step_tries: 0, incomplete: true}}

          pause ->
            Process.send_after(self(), :step, pause)
            {:noreply, %{state | step_tries: state.step_tries + 1}}
        end
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_call(:sync, _from, %{cursor: nil} = state), do: {:reply, answer(state), state}
  def handle_call(:sync, from, state), do: {:noreply, %{state | waiting: [from | state.waiting]}}

  defp answer(state) do
    if state.last == :ok and MapSet.size(state.unwritten) == 0,
      do: :ok,
      else: {:error, :incomplete}
  end

  defp finish(state) do
    state = %{state | cursor: nil, last: if(state.incomplete, do: :incomplete, else: :ok)}
    Enum.each(state.waiting, &GenServer.reply(&1, answer(state)))

    next = if state.incomplete, do: state.retry_sweep, else: state.every
    state = schedule_sweep(state, next)

    {:noreply, %{state | waiting: [], incomplete: false}}
  end

  # The next sweep, `after_ms` from now, unless one is due sooner: the
  # timer waiting is replaced, so there is never more than one.
  defp schedule_sweep(state, nil), do: state

  defp schedule_sweep(state, after_ms) do
    left = state.sweep_timer && Process.read_timer(state.sweep_timer)

    if is_integer(left) and left <= after_ms do
      state
    else
      if state.sweep_timer, do: Process.cancel_timer(state.sweep_timer)
      ref = make_ref()
      %{state | sweep_ref: ref, sweep_timer: Process.send_after(self(), {:sweep, ref}, after_ms)}
    end
  end

  # An event as it is written, or again after a failure: its copy is
  # made if its session is Joseph's, and tried again later if that could
  # not be done, or withheld something another try may not.
  defp live(event, attempt, state) do
    key = {event.session_id, event.seq}

    case guarded(fn -> kind(event.session_id, state) end, :error) do
      {"coordinator", state} ->
        case guarded(fn -> state.write.([event]) end, :error) do
          %{failed: [], retry: []} ->
            %{state | unwritten: MapSet.delete(state.unwritten, key)}

          %{failed: [], retry: [_withheld]} ->
            state = %{state | unwritten: MapSet.delete(state.unwritten, key)}
            retry(event, attempt, state)

          _failed ->
            retry(event, attempt, %{state | unwritten: MapSet.put(state.unwritten, key)})
        end

      # Not Joseph's: no copy, and nothing left to try, though an earlier
      # try that could not read the kind marked it unwritten.
      {_kind, state} ->
        %{state | unwritten: MapSet.delete(state.unwritten, key)}

      :error ->
        retry(event, attempt, %{state | unwritten: MapSet.put(state.unwritten, key)})
    end
  end

  # After the last pause the event is left to the sweep, which takes up
  # whatever has no current copy or withholds for a reason worth another
  # try; the next sweep comes sooner while a copy is missing.
  defp retry(event, attempt, state) do
    key = {event.session_id, event.seq}

    case Enum.at(state.retry_backoff, attempt) do
      nil ->
        cond do
          not MapSet.member?(state.unwritten, key) ->
            state

          state.cursor != nil ->
            %{state | unwritten: MapSet.delete(state.unwritten, key), incomplete: true}

          true ->
            state = schedule_sweep(state, state.retry_sweep)
            %{state | unwritten: MapSet.delete(state.unwritten, key), last: :incomplete}
        end

      pause ->
        Process.send_after(self(), {:retry, event, attempt + 1}, pause)
        state
    end
  end

  # The kind of a session, read once and kept: a session's kind never
  # changes. A database error raises, for the caller to try again.
  defp kind(session_id, state) do
    case state.kinds do
      %{^session_id => kind} ->
        {kind, state}

      _ ->
        case state.session_kind.(session_id) do
          nil -> {nil, state}
          kind -> {kind, put_in(state.kinds[session_id], kind)}
        end
    end
  end

  defp session_kind(session_id) do
    case Repo.get(Session, session_id) do
      %Session{kind: kind} -> kind
      nil -> nil
    end
  end

  defp guarded(fun, fallback) do
    fun.()
  rescue
    exception ->
      Logger.warning("Masking the history failed: #{inspect(exception.__struct__)}")
      fallback
  end
end
