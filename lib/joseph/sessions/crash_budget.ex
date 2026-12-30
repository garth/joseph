defmodule Joseph.Sessions.CrashBudget do
  @moduledoc """
  Restarts session processes that crash, and gives each session a budget
  of crashes, so that one session whose process keeps crashing cannot use
  up a supervisor's restart intensity and take every other session down
  with it.

  Every session process is started through `start_session/1`, which the
  child spec from `session_spec/1` names. The child is `:temporary`, so
  the session supervisor never restarts it: this process watches each one
  it starts, and when one crashes it counts the crash and starts the
  session again itself, after a pause that grows with each crash (1
  second after the first and 5 after the second; `config :joseph,
  #{inspect(__MODULE__)}, backoff:`). A fault that clears within a few
  seconds, such as a busy database, costs a session nothing but the
  pause. A process that stops normally, or that went down with the
  session supervisor, is not counted, and the open sessions are then
  started by `Joseph.Sessions.Resumer`.

  Before a restart the session is read again, and one that has been
  closed (or deleted) is not started: its crashes are forgotten, since a
  closed session recovers nothing and the next call to it starts a fresh
  process.

  A session may crash 3 times in 60 seconds. On the third it is not
  started again and is given up: in a task of its own, the session is
  marked `failed` with a `crash_loop` event, its harness is stopped, its
  unread input is reported, and the session upstream gets a
  `task_failed` report, as for any other failure. A session that was
  closed by then is left as it is, with no event. If the database cannot
  be written, the task tries again for about a minute and a half, and
  then gives up with an error in the log; the session is left as it was,
  with no process, and its crashes are still counted, so it is given up
  again as soon as its process crashes once more. The agent is only
  stopped once the session has been marked `failed`.

  While that task runs, every start of the session is refused, which
  `Joseph.Sessions.ensure_started/1` answers with `{:error,
  :crash_loop}`, so the task is the only writer of the session's log and
  row. A process of the session that was started just before the third
  crash was counted is stopped by the task before it writes anything.

  The counts and the mark of a session being given up are kept in an ETS
  table that `Joseph.Sessions.Tree` owns, not in this process. A crash of
  this process restarts the session supervisor and the resumer after it,
  and the new one still knows which sessions are being given up and how
  often each has crashed. The mark holds the task's pid and counts only
  while that process is alive, so a task that is killed, with the task
  supervisor or otherwise, does not leave its session refused for good;
  its transaction is rolled back, the session is still open and still
  over its budget, and it is given up again at its next crash.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias Joseph.Harness
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Input, Server, Session}
  alias Joseph.Tasks.Endings

  @crashes 3
  @window_seconds 60

  # The pause before each restart, by the number of recent crashes.
  @backoff [1_000, 5_000]

  # The pauses between attempts to mark a session `failed`.
  @retries [1_000, 2_000, 4_000, 8_000, 15_000, 30_000, 30_000]

  @table __MODULE__
  @task_supervisor Joseph.Sessions.TaskSupervisor
  @session_supervisor Joseph.Sessions.Supervisor

  # A progress reminder from the server is not a message the agent had to
  # read, as in `Joseph.Sessions.Server`.
  @reminder_key "progress_reminder:"

  def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "How many crashes a session may have, and in how many seconds."
  def limit, do: {@crashes, @window_seconds}

  @doc """
  Makes the table of counts. `Joseph.Sessions.Tree` calls it in its own
  process, so that the table outlives this one.
  """
  def create_table do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
  end

  @doc """
  The child spec for a session's process: `Joseph.Sessions.Server`'s own,
  started through `start_session/1` and never restarted by its
  supervisor.
  """
  def session_spec(session_id) do
    Supervisor.child_spec({Server, session_id},
      start: {__MODULE__, :start_session, [session_id]},
      restart: :temporary
    )
  end

  @doc false
  # Runs in the session supervisor's process.
  def start_session(session_id) do
    if giving_up?(session_id) do
      :ignore
    else
      with {:ok, pid} <- Server.start_link(session_id) do
        GenServer.cast(__MODULE__, {:watch, session_id, pid, self()})
        {:ok, pid}
      end
    end
  end

  @doc "Whether a task is giving the session up at this moment."
  def giving_up?(session_id) do
    case :ets.lookup(@table, {:giving_up, session_id}) do
      [{_key, pid}] -> Process.alive?(pid)
      [] -> false
    end
  rescue
    # No table: the tree is starting.
    ArgumentError -> false
  end

  @doc """
  How the session stands: its crashes in the window, whether a restart
  of it is due and whether it is being given up.
  """
  def info(session_id), do: GenServer.call(__MODULE__, {:info, session_id})

  @impl true
  def init(nil) do
    if :ets.whereis(@table) == :undefined, do: create_table()
    schedule_sweep()

    {:ok,
     %{
       # Monitor => {session ID, the supervisor that started it}.
       monitors: %{},
       # Session ID => {:timer, timer, token} or {:task, ref}, for the
       # restarts that are due.
       restarts: %{},
       # Task ref => {:restart, session ID} or {:give_up, session ID, pid}.
       tasks: %{}
     }}
  end

  @impl true
  def handle_call({:info, session_id}, _from, state) do
    info = %{
      crashes: length(recent(session_id, now())),
      restarting: Map.has_key?(state.restarts, session_id),
      giving_up: giving_up?(session_id)
    }

    {:reply, info, state}
  end

  @impl true
  # A start that is not a restart of ours stands in for one that is due.
  def handle_cast({:watch, session_id, pid, supervisor}, state) do
    state = put_in(state.monitors[Process.monitor(pid)], {session_id, supervisor})

    case state.restarts do
      %{^session_id => {:timer, timer, _token}} ->
        Process.cancel_timer(timer)
        {:noreply, %{state | restarts: Map.delete(state.restarts, session_id)}}

      _none ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _monitors} ->
        task_ended(state, ref, {:error, reason})

      {{session_id, supervisor}, monitors} ->
        state = %{state | monitors: monitors}

        cond do
          not crash?(reason) -> {:noreply, state}
          # It went down with the session supervisor, which the tree
          # starts again with the resumer after it.
          not Process.alive?(supervisor) -> {:noreply, state}
          true -> {:noreply, crashed(state, session_id, reason)}
        end
    end
  end

  def handle_info({:restart, session_id, token}, state) do
    case state.restarts do
      %{^session_id => {:timer, _timer, ^token}} ->
        task = Task.Supervisor.async_nolink(@task_supervisor, fn -> restart(session_id) end)

        {:noreply,
         %{
           state
           | restarts: Map.put(state.restarts, session_id, {:task, task.ref}),
             tasks: Map.put(state.tasks, task.ref, {:restart, session_id})
         }}

      _stale ->
        {:noreply, state}
    end
  end

  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    task_ended(state, ref, result)
  end

  def handle_info(:sweep, state) do
    sweep()
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # `:noproc` is a process that was gone before it could be watched. How
  # it ended is not known, so it counts as a crash; the restart then finds
  # out whether its session was closed, which is how a process stops
  # normally.
  defp crash?(:normal), do: false
  defp crash?(:shutdown), do: false
  defp crash?({:shutdown, _}), do: false
  defp crash?(_reason), do: true

  defp crashed(state, session_id, reason) do
    if giving_up?(session_id) do
      state
    else
      state = cancel_restart(state, session_id)
      crashes = record_crash(session_id, reason)

      if crashes >= @crashes do
        trip(state, session_id, crashes, reason)
      else
        schedule_restart(state, session_id, pause(crashes))
      end
    end
  end

  defp task_ended(state, ref, result) do
    case Map.pop(state.tasks, ref) do
      {nil, _tasks} ->
        {:noreply, state}

      {{:restart, session_id}, tasks} ->
        state = %{state | tasks: tasks, restarts: drop_restart(state.restarts, session_id, ref)}
        {:noreply, restarted(state, session_id, result)}

      {{:give_up, session_id, pid}, tasks} ->
        :ets.delete_object(@table, {{:giving_up, session_id}, pid})
        # A session left as it was keeps its crashes, so that it is given
        # up again at its next one.
        unless result == :error or match?({:error, _}, result), do: forget(session_id)
        {:noreply, %{state | tasks: tasks}}
    end
  end

  defp restarted(state, session_id, result) do
    case result do
      {:ok, _pid} ->
        state

      # The session was closed, or is gone: nothing needs its process.
      reason when reason in [:closed, :gone, {:error, :not_found}] ->
        forget(session_id)
        state

      {:error, :crash_loop} ->
        state

      # The process could not even start, which is a crash of its own.
      {:error, reason} ->
        crashed(state, session_id, reason)
    end
  end

  defp drop_restart(restarts, session_id, ref) do
    case restarts do
      %{^session_id => {:task, ^ref}} -> Map.delete(restarts, session_id)
      _other -> restarts
    end
  end

  defp schedule_restart(state, session_id, pause) do
    token = make_ref()
    timer = Process.send_after(self(), {:restart, session_id, token}, pause)
    put_in(state.restarts[session_id], {:timer, timer, token})
  end

  defp cancel_restart(state, session_id) do
    case Map.pop(state.restarts, session_id) do
      {{:timer, timer, _token}, restarts} ->
        Process.cancel_timer(timer)
        %{state | restarts: restarts}

      # A restart under way finds the session started or refused.
      {_task_or_nil, _restarts} ->
        state
    end
  end

  defp pause(crashes) do
    backoff = config(:backoff, @backoff)
    Enum.at(backoff, crashes - 1, List.last(backoff))
  end

  @doc false
  # Runs in a task: starts the session again unless it has been closed.
  def restart(session_id) do
    case Repo.get(Session, session_id) do
      nil ->
        :gone

      session ->
        if Session.closed?(session), do: :closed, else: Sessions.ensure_started(session_id)
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  ## Counts

  defp now, do: System.monotonic_time(:millisecond)

  defp window_start(now), do: now - :timer.seconds(@window_seconds)

  defp recent(session_id, now) do
    since = window_start(now)

    case :ets.lookup(@table, {:crashes, session_id}) do
      [{_key, _newest, times, _reason}] -> Enum.filter(times, &(&1 > since))
      [] -> []
    end
  end

  defp record_crash(session_id, reason) do
    now = now()
    times = [now | recent(session_id, now)]
    :ets.insert(@table, {{:crashes, session_id}, now, times, reason})
    length(times)
  end

  defp forget(session_id), do: :ets.delete(@table, {:crashes, session_id})

  defp schedule_sweep, do: Process.send_after(self(), :sweep, :timer.seconds(@window_seconds))

  # Takes out the counts whose crashes are all older than the window, and
  # the marks of tasks that have ended.
  defp sweep do
    since = window_start(now())
    :ets.select_delete(@table, [{{{:crashes, :_}, :"$1", :_, :_}, [{:<, :"$1", since}], [true]}])

    for [session_id, pid] <- :ets.match(@table, {{:giving_up, :"$1"}, :"$2"}),
        not Process.alive?(pid) do
      :ets.delete_object(@table, {{:giving_up, session_id}, pid})
    end
  end

  ## Giving up

  defp trip(state, session_id, crashes, reason) do
    Logger.error(
      "Session #{session_id} crashed #{crashes} times in #{@window_seconds} seconds " <>
        "and will not be restarted"
    )

    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        # Waits until the mark is in the table, so that no start of the
        # session can slip in before it.
        receive do
          :go -> give_up(session_id, crashes, reason, config(:retries, @retries))
        after
          5_000 -> :error
        end
      end)

    :ets.insert(@table, {{:giving_up, session_id}, task.pid})
    send(task.pid, :go)
    put_in(state.tasks[task.ref], {:give_up, session_id, task.pid})
  end

  @doc false
  # Marks the session `failed` and tells the session upstream, trying
  # again after each pause in `retries` while that fails. Returns
  # `:failed`, `:closed` when the session was closed already, `:gone`, or
  # `:error` when every attempt failed.
  def give_up(session_id, crashes, reason, retries) do
    stop_process(session_id)

    case give_up(session_id, crashes, reason) do
      :error ->
        case retries do
          [pause | rest] ->
            Process.sleep(pause)
            give_up(session_id, crashes, reason, rest)

          [] ->
            Logger.error(
              "Gave up trying to mark session #{session_id} failed; it is left as it was, " <>
                "with no process"
            )

            :error
        end

      result ->
        result
    end
  end

  # A process started after the last crash and before the mark went in.
  # Stopping it waits for what it is doing, so it writes nothing more.
  defp stop_process(session_id) do
    case Registry.lookup(Joseph.Sessions.Registry, session_id) do
      [{pid, _value}] -> DynamicSupervisor.terminate_child(@session_supervisor, pid)
      [] -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  defp give_up(session_id, crashes, reason) do
    text =
      "Its process crashed #{crashes} times in #{@window_seconds} seconds " <>
        "and was not started again" <> describe(reason)

    case Repo.get(Session, session_id) do
      nil -> :gone
      session -> fail_session(session, crashes, reason, text)
    end
  rescue
    error ->
      Logger.error(
        "Could not mark session #{session_id} failed: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
      )

      :error
  catch
    :exit, exit_reason ->
      Logger.error(
        "Could not mark session #{session_id} failed: #{Joseph.Failure.describe(:exit, exit_reason, __STACKTRACE__)}"
      )

      :error
  end

  defp fail_session(session, crashes, reason, text) do
    if Session.transition_allowed?(session.status, "failed") do
      {:ok, {session, events}} =
        Repo.transaction(fn ->
          next = next_seq(session.id)

          crash_event =
            insert_event!(session.id, next, %{
              type: "crash_loop",
              payload: %{
                reason: text,
                crashes: crashes,
                seconds: @window_seconds,
                error: reason && words(reason)
              }
            })

          {lost, input_events} = lose_inputs!(session.id, next + 1)
          {session, status_event} = fail!(session, next + 1 + length(lost))

          # What is owed about it is written down with the failure, so
          # that a stop between the two loses no report.
          payload = Joseph.Tasks.with_widgets(%{reason: "crash_loop: " <> text}, session)
          Endings.record!(session, report: {"task_failed", payload}, lost: lost)
          {session, [crash_event | input_events] ++ [status_event]}
        end)

      Enum.each(events, &Sessions.broadcast/1)
      Joseph.Tasks.Dispatcher.kick()
      stop_harness(session)
      Endings.settle(session.id)
      :failed
    else
      :closed
    end
  end

  # The agent may still be running in its terminal, with nobody left to
  # hear from it.
  defp stop_harness(session) do
    with {:ok, adapter} <- Harness.fetch(session.harness),
         {:error, reason} <- adapter.stop(session) do
      Logger.warning("Could not stop the agent of #{session.id}: #{Joseph.Failure.name(reason)}")
    end
  rescue
    error ->
      Logger.warning(
        "Could not stop the agent of #{session.id}: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
      )
  catch
    :exit, reason ->
      Logger.warning(
        "Could not stop the agent of #{session.id}: #{Joseph.Failure.describe(:exit, reason, __STACKTRACE__)}"
      )
  end

  defp lose_inputs!(session_id, seq) do
    inputs =
      Repo.all(
        from i in Input,
          where: i.session_id == ^session_id and i.state in ^Input.outstanding_states(),
          order_by: i.seq
      )
      |> Enum.reject(&reminder?/1)
      |> Enum.map(&Joseph.Sessions.known/1)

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

  defp insert_event!(session_id, seq, attrs) do
    event = session_id |> Event.changeset(seq, attrs) |> Repo.insert!()
    # As the session's own process does for each event it writes.
    Joseph.Needs.project(event, Repo.get!(Session, session_id))
    event
  end

  defp next_seq(session_id) do
    (Repo.one(from e in Event, where: e.session_id == ^session_id, select: max(e.seq)) || 0) + 1
  end

  defp describe(nil), do: "."

  # Joseph and the user read this, and a crash's reason can hold the text
  # of an input, so it is described without it.
  defp describe(reason), do: ". The last crash: " <> words(reason)

  defp words(reason) do
    {words, _stacktrace} = Joseph.Failure.crash(reason)
    words
  end

  defp config(key, default),
    do: Application.get_env(:joseph, __MODULE__, []) |> Keyword.get(key, default)
end
