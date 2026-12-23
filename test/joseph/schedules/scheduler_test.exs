defmodule Joseph.Schedules.SchedulerTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Schedules
  alias Joseph.Schedules.{Scheduler, State}
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Session}
  alias Joseph.Tasks

  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

  setup do
    stop_sessions_on_exit()
    Schedules.reload()

    on_exit(fn ->
      File.rm_rf!(Paths.get(:vault))
      Schedules.reload()
    end)

    %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp utc(text) do
    {:ok, at, 0} = DateTime.from_iso8601(text)
    at
  end

  defp write(id, front_matter, prompt \\ "Do the thing.") do
    {:ok, schedule} = Schedules.write(id, "---\n#{front_matter}\n---\n#{prompt}\n")
    schedule
  end

  defp state(id), do: Repo.get(State, id)

  defp next(id), do: state(id).next_run_at |> DateTime.truncate(:second)

  @nine ~s(when: "0 21 * * *"\ntz: America/Toronto)

  describe "a schedule for 21:00 in Toronto" do
    test "fires at 21:00 there, before and after the clocks change", %{coordinator: coordinator} do
      write("evening", @nine <> "\noverlap: parallel")

      # Friday 12 March 2027, midday in Toronto. The clocks go forward on
      # Sunday the 14th.
      assert Scheduler.run(utc("2027-03-12T17:00:00Z")) == []
      assert next("evening") == utc("2027-03-13T02:00:00Z")

      # One second before 21:00 EST nothing happens.
      assert Scheduler.run(utc("2027-03-13T01:59:59Z")) == []
      assert Tasks.list_tasks() == []

      # At 21:00 EST, which is 02:00 UTC, it fires.
      assert Scheduler.run(utc("2027-03-13T02:00:00Z")) == [{"evening", "started"}]
      assert [%Session{} = task] = Tasks.list_tasks()
      assert task.origin == "schedule/evening"
      assert task.parent_id == coordinator.id
      assert [%Input{body: "Do the thing."}] = Sessions.list_inputs(task.id)

      # Saturday is still on winter time.
      assert next("evening") == utc("2027-03-14T02:00:00Z")
      assert Scheduler.run(utc("2027-03-14T02:00:01Z")) == [{"evening", "started"}]

      # Sunday is on summer time: 21:00 EDT is 01:00 UTC, an hour sooner.
      assert next("evening") == utc("2027-03-15T01:00:00Z")
      assert Scheduler.run(utc("2027-03-15T00:59:59Z")) == []
      assert Scheduler.run(utc("2027-03-15T01:00:00Z")) == [{"evening", "started"}]
      assert next("evening") == utc("2027-03-16T01:00:00Z")

      assert length(Tasks.list_tasks()) == 3
    end

    test "records when it fired and the task it started" do
      write("evening", @nine)
      Scheduler.run(utc("2027-07-01T12:00:00Z"))
      fired_at = utc("2027-07-02T01:00:00Z")
      Scheduler.run(fired_at)

      [task] = Tasks.list_tasks()
      state = state("evening")
      assert DateTime.compare(state.last_run_at, fired_at) == :eq
      assert state.last_session_id == task.id
      assert state.last_outcome == "started"
      assert state.failure_count == 0

      assert [%{schedule: %{id: "evening"}, next_run_at: next_run, last_run_at: last_run}] =
               Schedules.overview(fired_at)

      assert DateTime.compare(next_run, utc("2027-07-03T01:00:00Z")) == :eq
      assert DateTime.compare(last_run, fired_at) == :eq
    end

    test "moves with its zone when the zone is changed, and not otherwise" do
      write("evening", @nine)
      now = utc("2027-07-01T12:00:00Z")
      Scheduler.run(now)
      assert next("evening") == utc("2027-07-02T01:00:00Z")

      assert {:ok, %{tz: "Europe/London"}} = Schedules.set("evening", "tz", "Europe/London")
      Scheduler.plan(now)
      # 21:00 BST is 20:00 UTC, the same day.
      assert next("evening") == utc("2027-07-01T20:00:00Z")

      # The rest of the file is as it was.
      assert %{trigger: {:cron, "0 21 * * *"}, prompt: "Do the thing."} = Schedules.get("evening")
      assert {:error, {:invalid_schedule, _}} = Schedules.set("evening", "tz", "Mars/Olympus")
      assert Schedules.get("evening").tz == "Europe/London"
    end
  end

  describe "schedules made before zones were checked" do
    test "a file with no tz is in UTC, as it always was" do
      schedule = write("old", ~s(when: "0 21 * * *"))
      assert schedule.tz == "Etc/UTC"

      Scheduler.run(utc("2027-07-01T12:00:00Z"))
      assert next("old") == utc("2027-07-01T21:00:00Z")
    end

    test "a file that names a zone the database lacks is reported, not run" do
      File.mkdir_p!(Path.join(Paths.get(:vault), "schedules"))

      File.write!(
        Path.join([Paths.get(:vault), "schedules", "lost.md"]),
        "---\nwhen: \"0 21 * * *\"\ntz: Atlantis/Capital\n---\nDo the thing.\n"
      )

      Schedules.reload()
      assert Schedules.get("lost") == nil
      assert %{"lost.md" => [problem]} = Schedules.problems()
      assert problem =~ "tz must be the name of a time zone"
      assert Scheduler.run(utc("2027-07-01T21:00:00Z")) == []
    end
  end

  describe "once and at intervals" do
    test "a schedule that fires once does not fire again" do
      write("once", "at: 2027-07-01T09:00\ntz: America/Toronto")
      Scheduler.run(utc("2027-07-01T00:00:00Z"))
      assert next("once") == utc("2027-07-01T13:00:00Z")

      assert Scheduler.run(utc("2027-07-01T13:00:00Z")) == [{"once", "started"}]
      assert state("once").next_run_at == nil
      assert Scheduler.run(utc("2027-07-02T13:00:00Z")) == []
    end

    test "an interval counts from when the schedule was read, then from each firing" do
      write("often", "every: 30m\noverlap: parallel")
      Scheduler.run(utc("2027-07-01T10:00:00Z"))
      assert next("often") == utc("2027-07-01T10:30:00Z")

      # A tick that comes a little late does not push the next one back.
      assert Scheduler.run(utc("2027-07-01T10:30:02Z")) == [{"often", "started"}]
      assert next("often") == utc("2027-07-01T11:00:00Z")
    end
  end

  describe "paused" do
    test "a paused schedule does not fire, and counts from now when resumed" do
      write("evening", @nine)
      Scheduler.run(utc("2027-07-01T12:00:00Z"))

      assert {:ok, %{paused: true}} = Schedules.set("evening", "paused", true)
      assert Scheduler.run(utc("2027-07-02T01:00:00Z")) == []
      assert Scheduler.run(utc("2027-07-02T01:00:01Z")) == []
      assert state("evening").next_run_at == nil

      assert {:ok, %{paused: false}} = Schedules.set("evening", "paused", false)
      assert Scheduler.run(utc("2027-07-05T12:00:00Z")) == []
      assert next("evening") == utc("2027-07-06T01:00:00Z")
      assert Tasks.list_tasks() == []
    end
  end

  describe "missed" do
    # The server was down from before one firing until two days later.
    defp missed(setting) do
      write("evening", @nine <> "\nmissed: #{setting}\noverlap: parallel")
      Scheduler.run(utc("2027-07-01T12:00:00Z"))
      Scheduler.run(utc("2027-07-03T12:00:00Z"))
    end

    test "run-once fires once and goes on from now" do
      assert missed("run-once") == [{"evening", "started"}]
      assert next("evening") == utc("2027-07-04T01:00:00Z")
      assert Scheduler.run(utc("2027-07-03T12:00:01Z")) == []
    end

    test "skip fires nothing and goes on from now" do
      assert missed("skip") == [{"evening", "missed"}]
      assert next("evening") == utc("2027-07-04T01:00:00Z")
      assert Tasks.list_tasks() == []
    end

    test "run-all fires once for each" do
      assert missed("run-all") == [{"evening", "started"}]
      assert next("evening") == utc("2027-07-03T01:00:00Z")
      assert Scheduler.run(utc("2027-07-03T12:00:01Z")) == [{"evening", "started"}]
      assert next("evening") == utc("2027-07-04T01:00:00Z")
      assert Scheduler.run(utc("2027-07-03T12:00:02Z")) == []
    end
  end

  describe "overlap" do
    test "skip drops a firing while the last task is still at work" do
      write("often", "every: 30m")
      Scheduler.run(utc("2027-07-01T10:00:00Z"))
      assert Scheduler.run(utc("2027-07-01T10:30:00Z")) == [{"often", "started"}]
      assert Scheduler.run(utc("2027-07-01T11:00:00Z")) == [{"often", "skipped_overlap"}]
      assert [task] = Tasks.list_tasks()

      {:ok, _} = Sessions.set_status(task.id, "completed")
      assert Scheduler.run(utc("2027-07-01T11:30:00Z")) == [{"often", "started"}]
      assert length(Tasks.list_tasks()) == 2
    end
  end

  describe "send-to-session" do
    test "Joseph gets a report that says when it was due, in the schedule's zone",
         %{coordinator: coordinator} do
      write("call", @nine <> "\naction: send-to-session\nsession: coordinator", "Call the vet.")
      Scheduler.run(utc("2027-07-01T12:00:00Z"))
      assert Scheduler.run(utc("2027-07-02T01:00:00Z")) == [{"call", "sent"}]

      assert [%Input{sender: "schedule/call", body: body}] = Sessions.list_inputs(coordinator.id)

      assert %{
               "type" => "schedule_fired",
               "schedule" => %{"id" => "call"},
               "payload" => %{"message" => "Call the vet.", "due" => due}
             } = Jason.decode!(body)

      assert due == %{
               "local" => "Thu 1 Jul 2027 21:00 EDT (UTC-04:00)",
               "utc" => "2027-07-02T01:00:00Z",
               "time_zone" => "America/Toronto"
             }
    end

    # Reviews of PR #241, M2 and N3: the prompt went to Joseph as stored.
    test "Joseph's report masks the prompt", %{coordinator: coordinator} do
      write(
        "login",
        "every: 1h\naction: send-to-session\nsession: coordinator",
        "Log in.\npassword: hunter2"
      )

      Scheduler.run(utc("2027-07-01T10:00:00Z"))
      assert Scheduler.run(utc("2027-07-01T11:00:00Z")) == [{"login", "sent"}]

      assert [%Input{body: body}] = Sessions.list_inputs(coordinator.id)
      assert %{"payload" => %{"message" => "Log in.\npassword: [redacted]"}} = Jason.decode!(body)
    end

    test "another session gets the text as it is" do
      worker = running_session(%{name: "ops"})
      write("poke", "every: 1h\naction: send-to-session\nsession: ops", "Look at the queue.")
      Scheduler.run(utc("2027-07-01T10:00:00Z"))
      assert Scheduler.run(utc("2027-07-01T11:00:00Z")) == [{"poke", "sent"}]
      assert [%Input{body: "Look at the queue."}] = Sessions.list_inputs(worker.id)
    end
  end

  describe "a firing that fails" do
    test "is reported to Joseph, and the third in a row pauses the schedule",
         %{coordinator: coordinator} do
      write("poke", "every: 1h\naction: send-to-session\nsession: nobody")
      Scheduler.run(utc("2027-07-01T10:00:00Z"))

      assert Scheduler.run(utc("2027-07-01T11:00:00Z")) == [{"poke", "failed"}]
      assert Scheduler.run(utc("2027-07-01T12:00:00Z")) == [{"poke", "failed"}]
      assert state("poke").failure_count == 2
      refute Schedules.get("poke").paused

      assert Scheduler.run(utc("2027-07-01T13:00:00Z")) == [{"poke", "failed"}]
      assert Schedules.get("poke").paused
      assert Scheduler.run(utc("2027-07-01T14:00:00Z")) == []

      reports = for input <- Sessions.list_inputs(coordinator.id), do: Jason.decode!(input.body)
      assert [%{"type" => "schedule_failed"}, _, %{"payload" => last}] = reports
      assert %{"failures" => 3, "paused" => true, "error" => error} = last
      assert error =~ "nobody"
    end

    # Reviews of PR #241, M2 and N3: the error went to Joseph and to the
    # log as it was built from the schedule's file.
    test "is reported and logged with the error masked", %{coordinator: coordinator} do
      write("poke", "every: 1h\naction: send-to-session\nsession: \"ops pwd: swordfish\"")
      Scheduler.run(utc("2027-07-01T10:00:00Z"))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Scheduler.run(utc("2027-07-01T11:00:00Z")) == [{"poke", "failed"}]
        end)

      assert log =~ "could not fire"
      refute log =~ "swordfish"

      assert [%Input{body: body}] = Sessions.list_inputs(coordinator.id)
      assert %{"payload" => %{"error" => error}} = Jason.decode!(body)
      assert error =~ "no open session is called ops"
      refute error =~ "swordfish"
    end
  end
end
