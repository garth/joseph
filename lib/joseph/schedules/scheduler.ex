defmodule Joseph.Schedules.Scheduler do
  @moduledoc """
  Fires the schedules.

  It keeps one row for each schedule (`Joseph.Schedules.State`) with the
  instant of its next firing, in UTC, worked out by
  `Joseph.Schedules.Timing` from the schedule's file. Every `:tick`
  milliseconds (`config :joseph, :schedules, tick:`, a second unless set,
  `nil` to leave the scheduler off) it looks for schedules whose instant
  has come and fires them. It reads the clock as UTC and never the
  machine's zone.

  A schedule that is new, or whose file has changed, counts from the
  moment it is read: its next firing is the first one after that. Pausing
  and resuming are changes to the file, so a schedule that is resumed
  does not catch up on what it missed while paused.

  A firing with `action: new-session` delegates the schedule's text as a
  brief, on Joseph's behalf and through the delegation policy,
  to a task whose `origin` is `schedule/<id>`. One with `action:
  send-to-session` sends the text to the session named. Sent to
  Joseph's session, it goes as a `schedule_fired` report, so Joseph can
  tell it from what the user says.

  The settings, as far as they are carried out here:

    * `missed` is about a firing whose instant passed more than a minute
      ago, which means the server was not running then. `skip` drops it,
      `run-once` fires once for however many were missed, and `run-all`
      fires once for each.
    * `overlap: skip` drops a firing while the task the schedule started
      last has not ended. `queue` and `parallel` both hand the firing to
      the delegation policy, whose `max_concurrent` and `when_busy` decide
      whether it waits.
    * `report` is for Joseph, which is told what it means.

  A schedule's workspace may name a lane. On the direct lane one session
  works at a time for each repository, so a firing can find the lane
  taken, by the schedule's own last task or by any other. The first case
  is `overlap`'s. In the second the delegation policy decides, as it does
  for any busy workspace: the brief goes to the session there
  (`joined`), a new session waits behind it (`queued`), or, under
  `when_busy: ask`, nothing starts (`skipped_busy`) and Joseph
  gets a `schedule_skipped` report that names the task in the way.

  A firing that fails is reported to Joseph as `schedule_failed`,
  and after three in a row the schedule is paused in its file.
  """

  use GenServer

  require Logger

  import Ecto.Query

  alias Joseph.Coordinator
  alias Joseph.Repo
  alias Joseph.Schedules
  alias Joseph.Schedules.{Schedule, State, Timing, Zone}
  alias Joseph.Secrets
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  @late_after 60
  @max_failures 3

  def start_link(tick) do
    GenServer.start_link(__MODULE__, tick, name: __MODULE__)
  end

  @impl true
  def init(tick) do
    Process.send_after(self(), :tick, tick)
    {:ok, tick}
  end

  @impl true
  def handle_info(:tick, tick) do
    try do
      run()
    rescue
      error ->
        Logger.error(
          "The scheduler failed: " <> Joseph.Failure.describe(:error, error, __STACKTRACE__)
        )
    catch
      # Such as a call that was not answered in time. What was not done is
      # still due at the next tick.
      :exit, reason ->
        Logger.error(
          "The scheduler failed: " <> Joseph.Failure.describe(:exit, reason, __STACKTRACE__)
        )
    end

    Process.send_after(self(), :tick, tick)
    {:noreply, tick}
  end

  @doc """
  Gives every schedule that is new or changed its next firing, counted
  from `now`, and fires nothing. Safe to call from anywhere, so that a
  schedule just written has its next firing at once.
  """
  def plan(now \\ DateTime.utc_now()) do
    states = states()

    for schedule <- Schedules.list(),
        stale?(schedule, states[schedule.id]),
        do: plan(schedule, now)

    :ok
  end

  @doc """
  One round: plans what is new, then fires what is due at `now`. Returns
  `{id, outcome}` for each schedule that came due. Only the scheduler's
  own process calls this while the server runs; tests call it with a time
  of their choosing.
  """
  def run(now \\ DateTime.utc_now()) do
    schedules = Schedules.list()
    states = prune(states(), schedules)

    for schedule <- schedules,
        outcome = step(schedule, states[schedule.id], now),
        outcome != nil,
        do: {schedule.id, outcome}
  end

  # A schedule whose file has gone loses what the scheduler knew of it, as
  # `Joseph.Schedules.delete/1` does for one deleted through the server, so
  # that a schedule made again under its id inherits no run. A file that
  # is there but cannot be read keeps its row until it is mended.
  defp prune(states, schedules) do
    kept =
      MapSet.new(
        Enum.map(schedules, & &1.id) ++
          Enum.map(Map.keys(Schedules.problems()), &Path.rootname/1)
      )

    case for {id, _state} <- states, not MapSet.member?(kept, id), do: id do
      [] ->
        states

      gone ->
        Joseph.Widgets.exclusive(fn ->
          Repo.delete_all(from s in State, where: s.id in ^gone)
        end)

        Map.drop(states, gone)
    end
  end

  @doc "The instant `schedule` fires next as things stand at `now`, or `nil`."
  def next_run(schedule, state, now \\ DateTime.utc_now())
  def next_run(%Schedule{paused: true}, _state, _now), do: nil

  def next_run(%Schedule{} = schedule, state, now) do
    if stale?(schedule, state), do: Timing.next(schedule, now), else: state.next_run_at
  end

  defp states, do: State |> Repo.all() |> Map.new(&{&1.id, &1})

  defp stale?(_schedule, nil), do: true
  defp stale?(schedule, state), do: state.version != schedule.version

  defp step(schedule, state, now) do
    cond do
      stale?(schedule, state) ->
        plan(schedule, now)
        nil

      schedule.paused or state.next_run_at == nil ->
        nil

      DateTime.compare(state.next_run_at, now) == :gt ->
        nil

      true ->
        due(schedule, state, now)
    end
  end

  defp plan(schedule, now) do
    next = if schedule.paused, do: nil, else: usec(Timing.next(schedule, now))
    now = usec(now)

    Repo.insert!(
      %State{id: schedule.id, version: schedule.version, next_run_at: next},
      on_conflict: [set: [version: schedule.version, next_run_at: next, updated_at: now]],
      conflict_target: :id
    )

    Schedules.broadcast_runs_changed()
  end

  defp due(schedule, state, now) do
    late? = DateTime.diff(now, state.next_run_at) > @late_after

    cond do
      late? and schedule.missed == "skip" ->
        record(schedule, state, now, now, "missed", nil)

      schedule.action == "new-session" and schedule.overlap == "skip" and running?(state) ->
        record(schedule, state, now, now, "skipped_overlap", nil)

      true ->
        # A firing on time counts the next from its own instant, so that
        # an interval does not drift by the length of a tick.
        from = if late? and schedule.missed != "run-all", do: now, else: state.next_run_at

        # A session that gave no answer leaves the firing due, and the
        # next tick tries it again. The text sent to a session has a key,
        # so it is queued once however often it is sent.
        case Sessions.answered(fn -> fire(schedule, state.next_run_at) end) do
          {:error, :unanswered} ->
            Logger.warning("Schedule #{schedule.id} got no answer from a session, trying again")
            nil

          {:ok, outcome, session_id} ->
            record(schedule, state, now, from, outcome, session_id)

          {:error, reason} ->
            failed(schedule, state, now, from, reason)
        end
    end
  end

  defp running?(%State{last_session_id: nil}), do: false

  defp running?(%State{last_session_id: id}) do
    case Sessions.get_session(id) do
      %Session{} = session -> not Session.closed?(session)
      nil -> false
    end
  end

  defp fire(%Schedule{action: "new-session"} = schedule, _due) do
    with {:ok, coordinator} <- Coordinator.ensure_started(),
         {:ok, result} <- delegate(schedule, coordinator) do
      case result.decision do
        # Nothing was done: the workspace is busy and the policy says to
        # ask. Joseph did not make the request, so it is told.
        "ask" ->
          busy(schedule, result)
          {:ok, "skipped_busy", nil}

        "joined" ->
          {:ok, "joined", nil}

        decision ->
          {:ok, decision, result.task.id}
      end
    end
  end

  defp fire(%Schedule{action: "send-to-session"} = schedule, due) do
    with {:ok, session} <- target(schedule.session),
         {:ok, _input} <-
           Sessions.send_input(session.id, %{
             body: body(schedule, session, due),
             sender: origin(schedule),
             idempotency_key: "due:" <> DateTime.to_iso8601(due)
           }) do
      {:ok, "sent", nil}
    end
  end

  # Firing again after a start with no answer could start a second task, so
  # that firing fails and Joseph is told why.
  defp delegate(schedule, coordinator) do
    attrs = %{
      brief: schedule.prompt,
      name: schedule.id,
      harness: schedule.harness,
      model: schedule.model,
      effort: schedule.effort,
      workspace: schedule.workspace,
      origin: origin(schedule)
    }

    with {:error, :unanswered} <- Sessions.answered(fn -> Tasks.delegate(coordinator, attrs) end),
         do: {:error, :start_unanswered}
  end

  defp origin(schedule), do: "schedule/" <> schedule.id

  defp target("coordinator"), do: Coordinator.ensure_started()

  defp target(name) do
    by_id =
      case Ecto.UUID.cast(name) do
        {:ok, id} -> Sessions.get_session(id)
        :error -> nil
      end

    by_name =
      from s in Session,
        where: s.name == ^name and s.status not in ^Session.closed_statuses(),
        order_by: [desc: s.created_at],
        limit: 1

    case by_id || Repo.one(by_name) do
      %Session{} = session -> {:ok, session}
      nil -> {:error, {:no_session, name}}
    end
  end

  # Joseph gets a report, as it does from a task, so that it can
  # tell the schedule's text from the user's own words. The prompt is
  # masked, as `get_schedule` masks it: the file may have been written in
  # an earlier conversation, or by hand. Another session gets the prompt
  # as it is, as its instructions.
  defp body(schedule, %Session{kind: "coordinator"}, due) do
    Jason.encode!(
      %{
        type: "schedule_fired",
        schedule: %{id: schedule.id, report: schedule.report},
        payload: %{
          message: Secrets.masked(schedule.prompt),
          due: Zone.describe(due, zone(schedule))
        }
      },
      pretty: true
    )
  end

  defp body(schedule, _session, _due), do: schedule.prompt

  defp zone(%Schedule{trigger: {:every, _}}), do: user_zone()
  defp zone(%Schedule{trigger: {:at, %DateTime{}}}), do: user_zone()
  defp zone(%Schedule{tz: zone}), do: zone

  defp user_zone, do: Sessions.coordinator() |> Zone.of_user() |> elem(0)

  defp record(schedule, state, now, from, outcome, session_id) do
    fired? = outcome not in ~w(missed skipped_overlap skipped_busy)

    changes = %{
      next_run_at: usec(Timing.next(schedule, from)),
      last_run_at: if(fired?, do: usec(now), else: state.last_run_at),
      last_outcome: outcome,
      failure_count: if(fired?, do: 0, else: state.failure_count)
    }

    # A new run takes the place of the last as the schedule's feeder,
    # under the widgets' lock, so that no write of the old run's is in
    # flight once it has.
    if session_id do
      Joseph.Widgets.exclusive(fn ->
        state
        |> Ecto.Changeset.change(
          Map.merge(changes, %{
            last_session_id: session_id,
            last_session_version: schedule.version
          })
        )
        |> Repo.update!()
      end)
    else
      state |> Ecto.Changeset.change(changes) |> Repo.update!()
    end

    Schedules.broadcast_runs_changed()

    note(schedule, if(fired?, do: "schedule_fired", else: "schedule_skipped"), %{
      outcome: outcome,
      task_id: session_id
    })

    outcome
  end

  defp failed(schedule, state, now, from, reason) do
    failures = state.failure_count + 1
    pause? = failures >= @max_failures
    # Masked whole before it is cut, for the error names what the
    # schedule's file says, and a secret cut in two is found in neither
    # half. The log line and the report to Joseph get it masked too.
    error = reason |> error() |> Secrets.masked()

    state
    |> Ecto.Changeset.change(%{
      next_run_at: usec(Timing.next(schedule, from)),
      last_run_at: usec(now),
      # The tools mask it again when they give it.
      last_outcome: "failed: " <> String.slice(error, 0, 200),
      failure_count: failures
    })
    |> Repo.update!()

    Schedules.broadcast_runs_changed()
    Logger.warning("Schedule #{schedule.id} could not fire: #{error}")
    if pause?, do: Schedules.set(schedule.id, "paused", true)

    report(schedule, "schedule_failed", %{error: error, failures: failures, paused: pause?})
    "failed"
  end

  # A firing that found its workspace busy, under `when_busy: ask`. On the
  # direct lane that is any session at work on the repository's default
  # branch.
  defp busy(schedule, %{task: task, rule: rule}) do
    report(schedule, "schedule_skipped", %{
      reason: "busy",
      rule: rule,
      task: %{id: task.id, name: Secrets.masked_strings(task.name)},
      message:
        "This firing started nothing: the workspace it asked for is in use by the task " <>
          "named here, and the policy says to ask the user. Ask them whether to send " <>
          "the work to that task with send_to_task or to leave it until the next firing."
    })
  end

  defp report(schedule, type, payload) do
    with %Session{} = coordinator <- Sessions.coordinator(),
         false <- Session.closed?(coordinator) do
      Sessions.send_input(coordinator.id, %{
        body:
          Jason.encode!(
            %{
              type: type,
              schedule: %{id: schedule.id, report: schedule.report},
              payload: payload
            },
            pretty: true
          ),
        sender: origin(schedule)
      })
    end
  end

  # Every firing and every firing that was dropped is an event in the
  # log of Joseph's session, when there is one. A session too slow to answer
  # writes it when it can, and the firing stands.
  defp note(schedule, type, payload) do
    with %Session{} = coordinator <- Sessions.coordinator(),
         false <- Session.closed?(coordinator) do
      Sessions.answered(fn ->
        Sessions.append_event(coordinator.id, %{
          type: type,
          sender: origin(schedule),
          payload: Map.put(payload, :schedule, schedule.id)
        })
      end)
    end

    :ok
  end

  # The table keeps microseconds, and an instant worked out from a clock
  # time has none.
  defp usec(nil), do: nil
  defp usec(%DateTime{microsecond: {value, _precision}} = at), do: %{at | microsecond: {value, 6}}

  @doc "Says in words why a task could not be started, for a report and the log."
  def explain(reason), do: error(reason)

  defp error(:start_unanswered),
    do:
      "the server took too long to answer, so it is not known whether the task was started. " <>
        "Look for it in the list of tasks before you start it again"

  defp error({:no_session, name}), do: "no open session is called #{name}"
  defp error(reason) when is_binary(reason), do: reason
  defp error({:unsupported, _, _, _, _} = reason), do: Joseph.Harness.refusal(reason)

  defp error({:unknown_harness, name}),
    do:
      "no harness called #{name} is configured. The harnesses are: " <>
        Enum.join(Joseph.Harness.names(), ", ")

  defp error(reason), do: Joseph.Workspaces.explain(reason) || inspect(reason)
end
