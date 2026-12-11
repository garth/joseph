defmodule Joseph.Sessions.CrashBudget do
  @moduledoc """
  Gives each session a budget of crashes, so that one session whose
  process keeps crashing cannot use up the session supervisor's restart
  intensity and take every other session down with it.

  Every session process is started through `start_session/2`, which the
  child spec from `session_spec/1` names. The spec carries a token made
  when the session was asked to start. The `DynamicSupervisor` restarts a
  crashed child with the same arguments, so a start that comes with a
  token seen before is a restart after a crash, and nothing has to race
  the supervisor to find that out. A process that stops normally is not
  restarted (`restart: :transient`), so its token is dropped.

  A session may crash 3 times in 60 seconds. The start after the
  last of them is refused (`:ignore`, which takes the child off the
  supervisor) and the session is given up: in a task of its own, the
  session is marked `failed` with a `crash_loop` event, its harness is
  stopped, its unread input is reported, and the session upstream gets a
  `task_failed` report, as for any other failure. While that runs, and
  for the rest of the 60 seconds if the session was already closed, any
  start of it is refused, which `Joseph.Sessions.ensure_started/1` answers
  with `{:error, :crash_loop}`.

  The task writes to the session's log and row from outside the session's
  process. It is safe because no process of the session can run then:
  every start goes through this budget, which refuses them all until the
  task is done.

  The process keeps its counts in its own state. It starts before the
  session supervisor in `Joseph.Sessions.Tree`, so the counts outlive a
  restart of the supervisor.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias Joseph.Harness
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Input, Server, Session}

  @crashes 3
  @window_seconds 60

  # A progress reminder from the server is not a message the agent had to
  # read, as in `Joseph.Sessions.Server`.
  @reminder_key "progress_reminder:"

  def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "How many crashes a session may have, and in how many seconds."
  def limit, do: {@crashes, @window_seconds}

  @doc """
  The child spec for a session's process: `Joseph.Sessions.Server`'s own,
  started through `start_session/2`.
  """
  def session_spec(session_id) do
    Supervisor.child_spec({Server, session_id},
      start: {__MODULE__, :start_session, [session_id, make_ref()]}
    )
  end

  @doc false
  # Runs in the session supervisor's process, for a first start and for
  # each restart.
  def start_session(session_id, token) do
    case check(session_id, token) do
      :refuse ->
        :ignore

      _start ->
        case Server.start_link(session_id) do
          {:ok, pid} ->
            GenServer.cast(__MODULE__, {:watch, token, pid})
            {:ok, pid}

          other ->
            GenServer.cast(__MODULE__, {:not_started, token, other})
            other
        end
    end
  end

  # The budget is only missing while `Joseph.Sessions.Tree` restarts it,
  # and then the session supervisor is being restarted too.
  defp check(session_id, token) do
    GenServer.call(__MODULE__, {:start, session_id, token})
  catch
    :exit, _reason -> :fresh
  end

  @impl true
  def init(nil) do
    {:ok,
     %{
       # Start token => session ID, for the starts that may be restarted.
       tokens: %{},
       # Monitor => token, for the processes that are running.
       monitors: %{},
       # Session ID => the times of its recent crashes, newest first.
       crashes: %{},
       # Session ID => how its last crash ended, as far as it is known.
       reasons: %{},
       # Session ID => the ref of the task giving it up.
       tripped: %{}
     }}
  end

  @impl true
  def handle_call({:start, session_id, token}, _from, state) do
    now = System.monotonic_time(:millisecond)
    restart? = Map.has_key?(state.tokens, token)
    state = if restart?, do: crashed(state, session_id, now), else: fresh(state, session_id)
    since = now - :timer.seconds(@window_seconds)
    recent = state.crashes |> Map.get(session_id, []) |> Enum.count(&(&1 > since))

    cond do
      Map.has_key?(state.tripped, session_id) ->
        {:reply, :refuse, forget(state, token)}

      recent >= @crashes and restart? ->
        {:reply, :refuse, state |> forget(token) |> trip(session_id, recent)}

      recent >= @crashes ->
        {:reply, :refuse, forget(state, token)}

      true ->
        state = put_in(state.tokens[token], session_id)
        {:reply, if(restart?, do: :restart, else: :fresh), state}
    end
  end

  @impl true
  def handle_cast({:watch, token, pid}, state) do
    if Map.has_key?(state.tokens, token) do
      {:noreply, put_in(state.monitors[Process.monitor(pid)], token)}
    else
      {:noreply, state}
    end
  end

  # A process whose `init/1` raised is restarted with the same token, so
  # the token stays. Any other start that came to nothing is not.
  def handle_cast({:not_started, token, result}, state) do
    case result do
      {:error, {:shutdown, _}} ->
        {:noreply, forget(state, token)}

      {:error, {:already_started, _}} ->
        {:noreply, forget(state, token)}

      {:error, reason} ->
        {:noreply, note_reason(state, token, reason)}

      _ignore ->
        {:noreply, forget(state, token)}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        # A task giving a session up that crashed. Its session may be
        # started again once its crashes are older than the window.
        {_session_id, state} = untrip(state, ref)
        {:noreply, state}

      {token, monitors} ->
        state = %{state | monitors: monitors}

        if crash?(reason) do
          {:noreply, note_reason(state, token, reason)}
        else
          {:noreply, forget(state, token)}
        end
    end
  end

  # The task giving a session up has finished. A session it has marked
  # `failed` may be started again at once: recovery does nothing for a
  # closed session, so whatever made it crash is very likely behind it.
  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case untrip(state, ref) do
      {nil, state} ->
        {:noreply, state}

      {session_id, state} when result == :failed ->
        {:noreply,
         %{
           state
           | crashes: Map.delete(state.crashes, session_id),
             reasons: Map.delete(state.reasons, session_id)
         }}

      {_session_id, state} ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp crash?(:normal), do: false
  defp crash?(:shutdown), do: false
  defp crash?({:shutdown, _}), do: false
  defp crash?(_reason), do: true

  defp crashed(state, session_id, now) do
    since = now - :timer.seconds(@window_seconds)

    crashes =
      state.crashes
      |> Map.update(session_id, [now], &[now | &1])
      |> Map.new(fn {id, times} -> {id, Enum.filter(times, &(&1 > since))} end)
      |> Map.reject(fn {_id, times} -> times == [] end)

    %{state | crashes: crashes}
  end

  # Nothing runs for a session that is asked to start afresh, so no
  # earlier start of it can be restarted, and how its process last ended
  # is old news. Processes that went down with the session supervisor
  # leave their tokens behind until then.
  defp fresh(state, session_id) do
    %{
      state
      | tokens: Map.reject(state.tokens, fn {_token, id} -> id == session_id end),
        reasons: Map.delete(state.reasons, session_id)
    }
  end

  defp note_reason(state, token, reason) do
    case Map.fetch(state.tokens, token) do
      {:ok, session_id} -> put_in(state.reasons[session_id], reason)
      :error -> state
    end
  end

  defp forget(state, token), do: %{state | tokens: Map.delete(state.tokens, token)}

  defp trip(state, session_id, crashes) do
    reason = Map.get(state.reasons, session_id)

    Logger.error(
      "Session #{session_id} crashed #{crashes} times in #{@window_seconds} seconds " <>
        "and will not be restarted"
    )

    task =
      Task.Supervisor.async_nolink(Joseph.Sessions.TaskSupervisor, fn ->
        give_up(session_id, crashes, reason)
      end)

    put_in(state.tripped[session_id], task.ref)
  end

  defp untrip(state, ref) do
    case Enum.find(state.tripped, fn {_id, task_ref} -> task_ref == ref end) do
      nil ->
        {nil, state}

      {session_id, _ref} ->
        {session_id, %{state | tripped: Map.delete(state.tripped, session_id)}}
    end
  end

  @doc false
  # Marks the session `failed` and tells the session upstream. Returns
  # `:failed`, or `:closed` when the session was closed already and only
  # the event was written, or `:gone`.
  def give_up(session_id, crashes, reason) do
    text =
      "Its process crashed #{crashes} times in #{@window_seconds} seconds " <>
        "and was not started again" <> describe(reason)

    case Repo.get(Session, session_id) do
      nil -> :gone
      session -> give_up(session, crashes, reason, text)
    end
  rescue
    error ->
      Logger.error("Could not mark session #{session_id} failed: #{Exception.message(error)}")
      :error
  end

  defp give_up(session, crashes, reason, text) do
    {:ok, {session, failed?, lost, events}} =
      Repo.transaction(fn ->
        next = next_seq(session.id)

        crash_event =
          insert_event!(session.id, next, %{
            type: "crash_loop",
            payload: %{
              reason: text,
              crashes: crashes,
              seconds: @window_seconds,
              error: reason && inspect(reason, limit: 20, printable_limit: 500)
            }
          })

        if Session.transition_allowed?(session.status, "failed") do
          {lost, input_events} = lose_inputs!(session.id, next + 1)
          {session, status_event} = fail!(session, next + 1 + length(lost))
          {session, true, lost, [crash_event | input_events] ++ [status_event]}
        else
          {session, false, [], [crash_event]}
        end
      end)

    Enum.each(events, &Sessions.broadcast/1)

    if failed? do
      Joseph.Tasks.Dispatcher.kick()
      stop_harness(session)
      Joseph.Tasks.report_failure(session, "crash_loop: " <> text)
      Joseph.Tasks.report_undelivered(session, lost, "failed")
      :failed
    else
      :closed
    end
  end

  # The agent may still be running in its terminal, with nobody left to
  # hear from it.
  defp stop_harness(session) do
    with {:ok, adapter} <- Harness.fetch(session.harness), do: adapter.stop(session)
  rescue
    error ->
      Logger.warning("Could not stop the agent of #{session.id}: #{Exception.message(error)}")
  catch
    :exit, reason ->
      Logger.warning("Could not stop the agent of #{session.id}: #{inspect(reason)}")
  end

  defp lose_inputs!(session_id, seq) do
    inputs =
      Repo.all(
        from i in Input,
          where: i.session_id == ^session_id and i.state in ^Input.outstanding_states(),
          order_by: i.seq
      )
      |> Enum.reject(&reminder?/1)

    events =
      inputs
      |> Enum.with_index(seq)
      |> Enum.map(fn {input, seq} ->
        input |> Ecto.Changeset.change(state: "undelivered") |> Repo.update!()

        insert_event!(session_id, seq, %{
          type: "input_undelivered",
          sender: input.sender,
          device: input.device,
          payload: %{
            input_seq: input.seq,
            body: input.body,
            reason: "failed",
            was: input.state,
            idempotency_key: input.idempotency_key
          }
        })
      end)

    {inputs, events}
  end

  defp reminder?(%Input{sender: "server", idempotency_key: @reminder_key <> _}), do: true
  defp reminder?(_input), do: false

  defp fail!(session, seq) do
    failed =
      session
      |> Ecto.Changeset.change(%{
        status: "failed",
        attention: nil,
        ended_at: session.ended_at || DateTime.utc_now()
      })
      |> Repo.update!()

    event =
      insert_event!(session.id, seq, %{
        type: "status_changed",
        sender: "server",
        payload: %{from: session.status, to: "failed", reason: "crash_loop"}
      })

    {failed, event}
  end

  defp insert_event!(session_id, seq, attrs),
    do: session_id |> Event.changeset(seq, attrs) |> Repo.insert!()

  defp next_seq(session_id) do
    (Repo.one(from e in Event, where: e.session_id == ^session_id, select: max(e.seq)) || 0) + 1
  end

  defp describe(nil), do: "."

  defp describe({exception, _stacktrace}) when is_exception(exception),
    do: ". The last crash: " <> Exception.message(exception)

  defp describe(reason),
    do: ". The last crash: " <> inspect(reason, limit: 5, printable_limit: 200)
end
