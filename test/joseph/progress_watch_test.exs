defmodule Joseph.ProgressWatchTest do
  @moduledoc """
  A worker busy in a long turn with no progress note is reminded once to
  write one, and then reported upstream as `task_no_progress`, never for
  the same quiet spell as `task_stalled`. How much goes upstream follows
  the progress level: the user's setting, or the task's own.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Preferences
  alias Joseph.Sessions
  alias Joseph.Sessions.{Server, Session}
  alias Joseph.Tasks

  @settings ~w(progress_reminder_after no_progress_report_after no_progress_report_every
               progress_batch_every stall_after)a

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    Fake.mid_turn(true)

    saved = for key <- @settings, do: {key, Application.get_env(:joseph, key)}

    on_exit(fn ->
      for {key, value} <- saved, do: Application.put_env(:joseph, key, value)
    end)

    Application.put_env(:joseph, :progress_reminder_after, 40)
    Application.put_env(:joseph, :no_progress_report_after, 40)
    Application.put_env(:joseph, :no_progress_report_every, 60_000)
    Application.put_env(:joseph, :progress_batch_every, 60_000)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    %{coordinator: coordinator}
  end

  defp start(coordinator, attrs \\ %{}) do
    {:ok, %Session{status: "running"} = task} =
      Tasks.start_task(coordinator, Map.merge(%{brief: "Port the importer", name: "port"}, attrs))

    task
  end

  defp check(task) do
    [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, task.id)
    send(pid, :check_agent)
    # Any call is answered after the check has been made.
    Sessions.pending_permissions(task.id)
    Sessions.get_session(task.id)
  end

  defp reports(coordinator, type) do
    for input <- Sessions.list_inputs(coordinator.id),
        body = Jason.decode!(input.body),
        body["type"] == type,
        do: Map.put(body, "key", input.idempotency_key)
  end

  defp events(task, type), do: for(%{type: ^type} = e <- Sessions.list_events(task.id), do: e)

  defp reminders(task), do: events(task, "progress_reminded")

  # How many reminders were typed in to any agent since the test began.
  defp nudges(found \\ 0) do
    nudge = Server.progress_nudge()

    receive do
      {:harness, :interject, _id, ^nudge} -> nudges(found + 1)
    after
      0 -> found
    end
  end

  describe "the reminder to the worker" do
    test "is typed in once the turn has gone long with no note, and not again in that time",
         %{coordinator: coordinator} do
      task = start(coordinator)
      Application.put_env(:joseph, :no_progress_report_after, 60_000)

      # Not long enough yet.
      Application.put_env(:joseph, :progress_reminder_after, 60_000)
      check(task)
      assert reminders(task) == []

      Application.put_env(:joseph, :progress_reminder_after, 40)
      Process.sleep(60)
      assert %Session{status: "running", attention: nil} = check(task)

      nudge = Server.progress_nudge()
      assert_received {:harness, :interject, id, ^nudge} when id == task.id
      assert nudge =~ "report_progress"
      assert nudge =~ "carry on"

      assert [%{payload: %{"sent" => true}}] = reminders(task)
      [input] = for i <- Sessions.list_inputs(task.id), i.sender == "server", do: i
      assert input.state == "sent"
      assert input.idempotency_key =~ "progress_reminder:#{task.id}:"

      # Within the next period, nothing more.
      Application.put_env(:joseph, :progress_reminder_after, 60_000)
      check(task)
      assert length(reminders(task)) == 1

      # Nothing went upstream for a reminder.
      assert reports(coordinator, "task_no_progress") == []
    end

    test "is not sent while the task has written a note in that time",
         %{coordinator: coordinator} do
      task = start(coordinator)
      Process.sleep(60)
      {:ok, _} = Tasks.report_progress(task, "Halfway through the importer.")

      check(task)
      assert reminders(task) == []

      Process.sleep(60)
      check(task)
      assert length(reminders(task)) == 1
    end

    test "is not sent to a task that is waiting, idle, blocked or stalled",
         %{coordinator: coordinator} do
      waiting = start(coordinator, %{name: "waiting"})
      {:ok, _} = Tasks.request_input(waiting, "Which branch?")

      idle = start(coordinator, %{name: "idle"})
      :ok = Sessions.signal(idle.id, "turn_ended", %{})

      blocked = start(coordinator, %{name: "blocked"})
      :ok = Sessions.signal(blocked.id, "notification", %{"waiting" => "trust"})
      assert Sessions.get_session(blocked.id).attention == "blocked"

      Process.sleep(60)

      for task <- [waiting, idle, blocked] do
        check(task)
        assert reminders(task) == [], "#{task.name} was reminded"
      end

      assert nudges() == 0
    end

    test "is not typed in where the harness cannot take a message during a turn, and the report follows",
         %{coordinator: coordinator} do
      Fake.mid_turn(false)
      task = start(coordinator)
      Process.sleep(60)
      check(task)

      assert [%{payload: %{"sent" => false}}] = reminders(task)
      assert for(i <- Sessions.list_inputs(task.id), i.sender == "server", do: i) == []

      Process.sleep(60)
      check(task)
      assert [_report] = reports(coordinator, "task_no_progress")
    end

    test "still waiting to be typed in when the turn ends is dropped, so it starts no turn",
         %{coordinator: coordinator} do
      Fake.hold("prompt not empty")
      task = start(coordinator)
      Process.sleep(60)
      check(task)

      [input] = for i <- Sessions.list_inputs(task.id), i.sender == "server", do: i
      assert input.state == "queued"

      Fake.hold(nil)
      :ok = Sessions.signal(task.id, "turn_ended", %{})

      [input] = for i <- Sessions.list_inputs(task.id), i.sender == "server", do: i
      assert input.state == "cancelled"
      assert Sessions.get_session(task.id).status == "idle"
    end

    test "does not stop the worker from completing", %{coordinator: coordinator} do
      task = start(coordinator)
      Process.sleep(60)
      check(task)
      assert [_] = reminders(task)

      assert {:ok, %Session{status: "completed"}} =
               Tasks.complete_task(Sessions.get_session(task.id), %{outcome: "done"})

      # Nor is it left in hand for ever: it reached the agent, and it is
      # settled when the task closes.
      assert [%{state: "delivered"}] =
               for(i <- Sessions.list_inputs(task.id), i.sender == "server", do: i)
    end

    test "still queued when the task closes is called off", %{coordinator: coordinator} do
      Fake.hold("prompt not empty")
      task = start(coordinator)
      Process.sleep(60)
      check(task)

      assert [%{state: "queued"}] =
               for(i <- Sessions.list_inputs(task.id), i.sender == "server", do: i)

      {:ok, _} = Tasks.fail_task(Sessions.get_session(task.id), "could not")

      assert [%{state: "cancelled"}] =
               for(i <- Sessions.list_inputs(task.id), i.sender == "server", do: i)
    end
  end

  describe "the report of no progress" do
    test "goes upstream once, with its key, when the reminder brought no note",
         %{coordinator: coordinator} do
      task = start(coordinator)
      Process.sleep(60)
      check(task)
      assert [reminder] = reminders(task)
      assert reports(coordinator, "task_no_progress") == []

      Process.sleep(60)
      assert %Session{status: "running", attention: nil} = check(task)

      assert [report] = reports(coordinator, "task_no_progress")
      assert report["task"]["id"] == task.id
      assert report["key"] == "task_no_progress:#{task.id}:#{reminder.seq}"
      assert is_binary(report["payload"]["quiet_since"])
      assert is_integer(report["payload"]["minutes"])
      assert report["payload"]["last_note"] == nil

      # Not again within no_progress_report_every, however long it goes on.
      for _ <- 1..3 do
        Process.sleep(60)
        check(task)
      end

      assert [_only] = reports(coordinator, "task_no_progress")
      assert length(events(task, "no_progress")) == 1
    end

    test "is not sent when a note came after the reminder", %{coordinator: coordinator} do
      task = start(coordinator)
      Process.sleep(60)
      check(task)
      {:ok, _} = Tasks.report_progress(task, "Importer ported; testing now.")

      Process.sleep(60)
      check(task)
      assert reports(coordinator, "task_no_progress") == []
    end

    test "carries the last note of the turn", %{coordinator: coordinator} do
      task = start(coordinator)
      {:ok, _} = Tasks.report_progress(task, "Started on the importer.")
      Process.sleep(60)
      check(task)
      Process.sleep(60)
      check(task)

      assert [report] = reports(coordinator, "task_no_progress")
      assert report["payload"]["last_note"] == "Started on the importer."
    end

    # Review of PR #172, finding 6: the note went upstream as stored.
    test "masks the last note it carries", %{coordinator: coordinator} do
      task = start(coordinator)
      {:ok, _} = Tasks.report_progress(task, "Logged in.\npassword: hunter2")
      Process.sleep(60)
      check(task)
      Process.sleep(60)
      check(task)

      assert [report] = reports(coordinator, "task_no_progress")
      assert report["payload"]["last_note"] == "Logged in.\npassword: [redacted]"
    end

    test "is never sent for a quiet spell that was reported as stalled",
         %{coordinator: coordinator} do
      task = start(coordinator)
      Process.sleep(60)
      check(task)
      assert [_] = reminders(task)

      # The terminal goes quiet as well: that is a stall, and only that is reported.
      Application.put_env(:joseph, :stall_after, 40)
      Fake.output_at(DateTime.add(DateTime.utc_now(), -900, :second))
      Process.sleep(60)
      assert check(task).attention == "stalled"
      check(task)

      assert [_] = reports(coordinator, "task_stalled")
      assert reports(coordinator, "task_no_progress") == []

      # It comes back to life. The stalled spell is over, so a new spell
      # starts from there, with a reminder first and no report yet.
      Fake.output_at(DateTime.add(DateTime.utc_now(), 60, :second))
      assert check(task).attention == nil
      assert reports(coordinator, "task_no_progress") == []
    end
  end

  describe "the progress level" do
    test "defaults to important and is saved without a restart" do
      assert Preferences.progress() == "important"
      assert {:ok, "all"} = Preferences.put_progress("all")
      assert Preferences.progress() == "all"
      assert {:error, :invalid} = Preferences.put_progress("loud")
      assert {:ok, "important"} = Preferences.put_progress("default")
      assert Preferences.progress() == "important"
    end

    test "off sends neither important notes nor the report of no progress",
         %{coordinator: coordinator} do
      {:ok, "off"} = Preferences.put_progress("off")
      task = start(coordinator)

      {:ok, _} = Tasks.report_progress(task, "Changed approach.", nil, important: true)
      assert reports(coordinator, "task_progress") == []

      Process.sleep(60)
      check(task)
      # The worker is still reminded, because the card shows its note.
      assert [_] = reminders(task)
      Process.sleep(60)
      check(task)
      assert reports(coordinator, "task_no_progress") == []

      # The note is still there for the card.
      assert %{payload: %{"message" => "Changed approach."}} =
               Sessions.latest_progress([task.id])[task.id]
    end

    test "important sends important notes at once and routine ones not at all",
         %{coordinator: coordinator} do
      task = start(coordinator)
      {:ok, _} = Tasks.report_progress(task, "Tests written.")
      {:ok, _} = Tasks.report_progress(task, "Scope grew.", nil, important: true)

      check(task)

      assert [%{"payload" => %{"message" => "Scope grew."}}] =
               reports(coordinator, "task_progress")

      assert reports(coordinator, "task_progress_batch") == []
    end

    test "all passes routine notes on in batches, at most one in each period",
         %{coordinator: coordinator} do
      {:ok, "all"} = Preferences.put_progress("all")
      task = start(coordinator)

      {:ok, _} = Tasks.report_progress(task, "Read the code.")
      {:ok, _} = Tasks.report_progress(task, "Wrote the parser.")
      {:ok, important} = Tasks.report_progress(task, "Scope grew.", nil, important: true)
      check(task)

      assert [batch] = reports(coordinator, "task_progress_batch")

      assert Enum.map(batch["payload"]["notes"], & &1["message"]) == [
               "Read the code.",
               "Wrote the parser."
             ]

      assert batch["key"] == "task_progress_batch:#{task.id}:#{important.seq - 1}"
      # The important note went by itself, at once.
      assert [_] = reports(coordinator, "task_progress")

      # More notes within the period wait for the next batch.
      {:ok, _} = Tasks.report_progress(task, "Parser tested.")
      {:ok, last} = Tasks.report_progress(task, "Importer wired up.")
      check(task)
      assert [_] = reports(coordinator, "task_progress_batch")

      Application.put_env(:joseph, :progress_batch_every, 20)
      Process.sleep(40)
      check(task)
      assert [_, second] = reports(coordinator, "task_progress_batch")

      assert Enum.map(second["payload"]["notes"], & &1["message"]) ==
               ["Parser tested.", "Importer wired up."]

      assert second["key"] == "task_progress_batch:#{task.id}:#{last.seq}"

      # Nothing new, nothing sent.
      Process.sleep(40)
      check(task)
      assert length(reports(coordinator, "task_progress_batch")) == 2
    end

    # Review of PR #172, finding 6: the notes went upstream as stored.
    test "the notes passed on in a batch are masked", %{coordinator: coordinator} do
      {:ok, "all"} = Preferences.put_progress("all")
      task = start(coordinator)
      {:ok, _} = Tasks.report_progress(task, "Logged in.\npassword: hunter2")
      check(task)

      assert [batch] = reports(coordinator, "task_progress_batch")

      assert [%{"message" => "Logged in.\npassword: [redacted]", "at" => at}] =
               batch["payload"]["notes"]

      assert is_binary(at)
    end

    test "a task's own level comes before the setting", %{coordinator: coordinator} do
      {:ok, "all"} = Preferences.put_progress("all")
      quiet = start(coordinator, %{name: "quiet", progress: "off"})
      {:ok, _} = Tasks.report_progress(quiet, "Routine.")
      {:ok, _} = Tasks.report_progress(quiet, "Scope grew.", nil, important: true)
      check(quiet)

      assert reports(coordinator, "task_progress") == []
      assert reports(coordinator, "task_progress_batch") == []

      {:ok, "off"} = Preferences.put_progress("off")
      loud = start(coordinator, %{name: "loud", progress: "all"})
      {:ok, _} = Tasks.report_progress(loud, "Routine.")
      check(loud)
      assert [_] = reports(coordinator, "task_progress_batch")

      {:ok, "important"} = Preferences.put_progress("important")
      chosen = start(coordinator, %{name: "chosen", progress: "important"})
      {:ok, _} = Tasks.report_progress(chosen, "Routine.")
      {:ok, _} = Tasks.report_progress(chosen, "Risky.", nil, important: true)
      check(chosen)
      assert [%{"task" => %{"name" => "chosen"}}] = reports(coordinator, "task_progress")
      assert [_] = reports(coordinator, "task_progress_batch")
    end

    test "start_task takes progress, refuses a level it does not know, and the task shows it",
         %{coordinator: coordinator} do
      assert {:ok, %{task: task}} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "Port it",
                 "name" => "port",
                 "progress" => "all"
               })

      assert {:ok, %{tasks: tasks}} = Tools.call(coordinator, "list_tasks", %{"full" => true})
      assert Enum.find(tasks, &(&1.id == task.id)).progress == "all"

      assert {:ok, %{task: %{progress: "all"}}} =
               Tools.call(coordinator, "get_task", %{"task_id" => task.id})

      assert {:error, message} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "Port it",
                 "name" => "other",
                 "progress" => "loud"
               })

      assert message =~ "progress must be off, important or all"

      {:ok, plain} = Tasks.start_task(coordinator, %{brief: "b", name: "plain"})
      {:ok, %{tasks: tasks}} = Tools.call(coordinator, "list_tasks", %{"full" => true})
      assert Enum.find(tasks, &(&1.id == plain.id)).progress == "default"

      tool = Enum.find(Tools.list(coordinator), &(&1.name == "start_task"))
      assert tool.inputSchema.properties.progress.enum == ["off", "important", "all"]
    end
  end

  describe "the instructions" do
    test "tell Joseph about the new reports and workers about the reminder",
         %{coordinator: coordinator} do
      joseph = Joseph.Coordinator.instructions()
      assert joseph =~ "task_progress_batch or task_no_progress"
      assert joseph =~ "widget_request, when a task asked for a widget change"
      assert joseph =~ "A task_progress_batch report holds a task's routine notes"
      assert joseph =~ "one short line"
      assert joseph =~ "or nothing if the notes add nothing"
      assert joseph =~ "A task_no_progress report means a task has been busy"
      assert joseph =~ ~r/tells\s+it\s+apart\s+from\s+task_stalled/

      assert joseph =~ ~r/get_task or\s+read_task_log/

      task = start(coordinator)
      worker = Joseph.Harness.context(task).instructions
      assert worker =~ ~r/the server sends you one short\s+reminder/
      assert worker =~ ~r/write the note and carry on/
    end
  end
end
