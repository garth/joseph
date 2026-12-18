defmodule Joseph.UnreportedStopTest do
  @moduledoc """
  A worker whose turn ends without `request_input`, `complete_task` or
  `fail_task` is reminded once and then reported upstream, and a session
  in a turn that has gone quiet is reported as stalled.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Sessions
  alias Joseph.Sessions.{Server, Session}
  alias Joseph.Tasks

  @question "I found two failing jobs. Should I fix the flaky one too, or only the build?"

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    Application.put_env(:joseph, :unreported_stop_grace, 0)

    on_exit(fn ->
      Application.put_env(:joseph, :unreported_stop_grace, nil)
      Application.put_env(:joseph, :stall_after, nil)
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Fix the CI", name: "ci-failures"})
    assert_receive {:harness, :start, _, "Fix the CI"}

    %{coordinator: coordinator, task: task}
  end

  defp stop(task, text \\ @question) do
    Sessions.signal(task.id, "turn_ended", %{"last_assistant_message" => text})
  end

  defp reports(coordinator) do
    for input <- Sessions.list_inputs(coordinator.id), do: Jason.decode!(input.body)
  end

  defp stops(task) do
    for %{type: "stopped_without_report"} = event <- Sessions.list_events(task.id),
        do: event.payload["action"] || event.payload[:action]
  end

  describe "a worker's turn that ends without a report" do
    test "gets the worker a reminder first, and upstream hears nothing yet",
         %{coordinator: coordinator, task: task} do
      :ok = stop(task)

      nudge = Server.nudge()
      assert_receive {:harness, :send, id, ^nudge} when id == task.id
      assert nudge =~ "request_input"

      assert %Session{status: "running", attention: nil} = Sessions.get_session(task.id)
      assert stops(task) == ["reminded"]
      assert reports(coordinator) == []
    end

    test "carries the worker's messages upstream masked, before they are shortened",
         %{coordinator: coordinator, task: task} do
      token = "ghp_R7xK2mQ9vL4pZ8wN3jH6tY1cF5bD0sA2gE7u"
      :ok = stop(task, "I set GH_TOKEN=#{token}. Should I deploy?")
      :ok = stop(task, String.duplicate("x", 5_000) <> "\npassword: hunter2-Xq9")

      assert [report] = reports(coordinator)
      assert report["type"] == "stopped_without_report"
      text = Jason.encode!(report) <> inspect(Sessions.list_events(task.id))
      refute text =~ token
      refute text =~ "hunter2"
      assert report["payload"]["last_message"] =~ "password: [redacted]"
      assert report["payload"]["earlier_message"] =~ "GH_TOKEN=[redacted]"
    end

    test "is reported upstream, with what the worker wrote, when it happens again",
         %{coordinator: coordinator, task: task} do
      :ok = stop(task)
      :ok = stop(task, "As I said: flaky one too, or only the build?")

      assert [report] = reports(coordinator)
      assert report["type"] == "stopped_without_report"
      assert report["task"] == %{"id" => task.id, "name" => "ci-failures"}
      assert report["payload"]["last_message"] == "As I said: flaky one too, or only the build?"
      assert report["payload"]["earlier_message"] == @question
      assert report["payload"]["times"] == 1

      assert %Session{status: "idle", attention: "stopped_without_report"} =
               Sessions.get_session(task.id)

      assert stops(task) == ["reminded", "reported"]
    end

    test "is not reported when the reminder makes the worker ask properly",
         %{coordinator: coordinator, task: task} do
      :ok = stop(task)
      {:ok, _} = Tasks.request_input(task, @question)
      :ok = stop(task, "Asked.")

      assert [%{"type" => "input_requested", "payload" => %{"question" => @question}}] =
               reports(coordinator)

      assert %Session{status: "waiting_input", attention: nil} = Sessions.get_session(task.id)
      assert stops(task) == ["reminded"]
    end

    test "is not reported when the reminder makes the worker finish",
         %{coordinator: coordinator, task: task} do
      :ok = stop(task, "All done.")
      {:ok, _} = Tasks.complete_task(task, %{outcome: "All done."})
      :ok = stop(task, "Reported.")

      assert [%{"type" => "task_completed"}] = reports(coordinator)
      assert stops(task) == ["reminded"]
    end

    test "a worker that keeps stopping is reminded once and reported once",
         %{coordinator: coordinator, task: task} do
      :ok = stop(task)
      assert_receive {:harness, :send, _, _nudge}
      :ok = stop(task)

      # Turns that someone starts in the terminal, each ending with nothing.
      for n <- 1..5 do
        :ok = Sessions.signal(task.id, "turn_started")
        :ok = stop(task, "Still waiting #{n}.")
      end

      refute_receive {:harness, :send, _, _}, 20
      assert [%{"type" => "stopped_without_report"}] = reports(coordinator)
      assert stops(task) == ["reminded", "reported"] ++ List.duplicate("noted", 5)
      assert Sessions.get_session(task.id).attention == "stopped_without_report"

      assert [_brief, _nudge] = Sessions.list_inputs(task.id)
    end

    test "each message from upstream allows one more reminder and one more report",
         %{coordinator: coordinator, task: task} do
      :ok = stop(task)
      :ok = stop(task)

      {:ok, input} = Tasks.send_to_task(coordinator, task.id, "Only the build. Carry on.")
      assert input.state == "delivered"
      assert %Session{status: "running", attention: nil} = Sessions.get_session(task.id)

      :ok = stop(task, "Done, I think.")
      assert length(reports(coordinator)) == 1
      :ok = stop(task, "Done, I think.")

      assert [_first, second] = reports(coordinator)
      assert second["payload"]["times"] == 2
      assert second["payload"]["earlier_message"] == nil
      assert stops(task) == ["reminded", "reported", "reminded", "reported"]
    end

    test "is left alone when a message was waiting for the worker",
         %{coordinator: coordinator, task: task} do
      {:ok, input} = Tasks.send_to_task(coordinator, task.id, "Also check the linter.")
      assert input.state == "queued"

      :ok = stop(task)

      assert_receive {:harness, :send, _, "Also check the linter."}
      assert Sessions.get_session(task.id).status == "running"
      assert stops(task) == []
      assert length(Sessions.list_inputs(task.id)) == 2
    end

    test "carries on without the text when the harness gives none",
         %{coordinator: coordinator, task: task} do
      :ok = Sessions.signal(task.id, "turn_ended", %{})
      :ok = Sessions.signal(task.id, "turn_ended", nil)

      assert [report] = reports(coordinator)
      assert report["payload"]["last_message"] == nil
    end

    test "keeps the end of a very long message", %{coordinator: coordinator, task: task} do
      long = String.duplicate("x", 10_000) <> " Which one?"
      :ok = stop(task, long)
      :ok = stop(task, long)

      assert [%{"payload" => %{"last_message" => text}}] = reports(coordinator)
      assert String.length(text) < 4_100
      assert String.ends_with?(text, "Which one?")
    end

    test "only concerns workers", %{coordinator: coordinator} do
      ops = create_session(%{kind: "long-running", name: "ops", harness: "claude-code"})
      {:ok, _} = Sessions.start(ops.id)
      :ok = Sessions.signal(ops.id, "ready")
      {:ok, _} = Sessions.send_input(ops.id, %{body: "Check the disks", sender: "user"})
      :ok = Sessions.signal(ops.id, "turn_ended", %{"last_assistant_message" => "All fine."})
      :ok = Sessions.signal(ops.id, "turn_started")
      :ok = Sessions.signal(ops.id, "turn_ended", %{"last_assistant_message" => "All fine."})

      assert %Session{status: "idle", attention: nil} = Sessions.get_session(ops.id)
      assert [_one] = Sessions.list_inputs(ops.id)
      assert reports(coordinator) == []
    end

    test "does nothing when it is turned off", %{coordinator: coordinator, task: task} do
      Application.put_env(:joseph, :unreported_stop_grace, nil)
      :ok = stop(task)

      assert %Session{status: "idle", attention: nil} = Sessions.get_session(task.id)
      assert stops(task) == []
      assert reports(coordinator) == []
    end
  end

  describe "the moment allowed after a turn ends" do
    test "a turn that starts within it is no stop", %{task: task} do
      # Longer than the test, so that the moment ends only when the test
      # says so, however slow the machine is.
      Application.put_env(:joseph, :unreported_stop_grace, 60_000)
      :ok = stop(task)
      [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, task.id)
      %{status_seq: ended} = :sys.get_state(pid)

      # A reply typed in while the turn was ending starts the next one.
      :ok = Sessions.signal(task.id, "turn_started")

      # The moment is over. The check was for the turn that ended.
      send(pid, {:unreported_stop, ended, @question})
      # Any call is answered after the check has been made.
      Sessions.pending_permissions(task.id)

      assert Sessions.get_session(task.id).status == "running"
      assert stops(task) == []
      refute_received {:harness, :send, _, _}
    end

    test "after it, a worker that is still idle is reminded", %{task: task} do
      Application.put_env(:joseph, :unreported_stop_grace, 50)

      :ok = stop(task)

      nudge = Server.nudge()
      assert_receive {:harness, :send, _, ^nudge}, 5_000
      assert stops(task) == ["reminded"]

      # The reminder waited for the moment to pass. The two clocks are not
      # the same one, so a little less than the whole of it is enough.
      events = Sessions.list_events(task.id)
      ended = Enum.find(events, &match?(%{payload: %{"reason" => "turn_ended"}}, &1))
      reminded = Enum.find(events, &(&1.type == "stopped_without_report"))
      assert DateTime.diff(reminded.inserted_at, ended.inserted_at, :millisecond) >= 40
    end

    test "is made again after a restart of the session's process", %{task: task} do
      Application.put_env(:joseph, :unreported_stop_grace, 60_000)
      :ok = stop(task)

      [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, task.id)
      ref = Process.monitor(pid)
      DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)
      assert_receive {:DOWN, ^ref, _, _, _}

      Application.put_env(:joseph, :unreported_stop_grace, 0)
      # Any call starts the process again.
      assert Sessions.pending_permissions(task.id) == []

      nudge = Server.nudge()
      assert_receive {:harness, :send, _, ^nudge}, 5_000
      assert stops(task) == ["reminded"]
    end
  end

  describe "a session in a turn that has gone quiet" do
    defp check(task) do
      [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, task.id)
      send(pid, :check_agent)
      # Any call is answered after the check has been made.
      Sessions.pending_permissions(task.id)
      Sessions.get_session(task.id)
    end

    defp stalls(task) do
      for %{type: type} <- Sessions.list_events(task.id),
          type in ["stalled", "stall_over"],
          do: type
    end

    # A time for the terminal's last output that is new whenever the check
    # is made, however slow the machine is.
    defp just_now, do: DateTime.add(DateTime.utc_now(), 60, :second)

    setup do
      Application.put_env(:joseph, :stall_after, 40)
      :ok
    end

    test "is marked as stalled and reported upstream once",
         %{coordinator: coordinator, task: task} do
      Fake.output_at(DateTime.add(DateTime.utc_now(), -900, :second))

      # The log has not been quiet for long enough yet.
      Application.put_env(:joseph, :stall_after, 60_000)
      assert check(task).attention == nil

      Application.put_env(:joseph, :stall_after, 40)
      Process.sleep(60)
      assert %Session{status: "running", attention: "stalled"} = check(task)
      assert check(task).attention == "stalled"

      assert [report] = reports(coordinator)
      assert report["type"] == "task_stalled"
      assert report["task"]["id"] == task.id
      assert is_binary(report["payload"]["quiet_since"])
      assert stalls(task) == ["stalled"]
    end

    test "is not marked while its terminal still shows something new",
         %{coordinator: coordinator, task: task} do
      Process.sleep(60)
      Fake.output_at(just_now())

      assert check(task).attention == nil
      assert reports(coordinator) == []
    end

    test "is not checked when the harness cannot say", %{coordinator: coordinator, task: task} do
      Process.sleep(60)

      assert check(task).attention == nil
      assert reports(coordinator) == []
    end

    test "loses the mark when it comes back, and is not reported twice in a turn",
         %{coordinator: coordinator, task: task} do
      old = DateTime.add(DateTime.utc_now(), -900, :second)
      Fake.output_at(old)
      Process.sleep(60)
      assert check(task).attention == "stalled"

      Fake.output_at(just_now())
      assert check(task).attention == nil

      Fake.output_at(old)
      assert check(task).attention == "stalled"

      assert stalls(task) == ["stalled", "stall_over", "stalled"]
      assert [_only] = reports(coordinator)
    end

    test "loses the mark when the turn ends", %{task: task} do
      Application.put_env(:joseph, :unreported_stop_grace, nil)
      Fake.output_at(DateTime.add(DateTime.utc_now(), -900, :second))
      Process.sleep(60)
      assert check(task).attention == "stalled"

      :ok = Sessions.signal(task.id, "turn_ended")
      assert %Session{status: "idle", attention: nil} = Sessions.get_session(task.id)
    end
  end

  describe "list_tasks and get_task" do
    test "say when a task last showed a sign of life, and why it needs a look",
         %{coordinator: coordinator, task: task} do
      output = DateTime.add(DateTime.utc_now(), 60, :second)
      Fake.output_at(output)

      {:ok, %{task: got}} = Tools.call(coordinator, "get_task", %{"task_id" => task.id})
      assert got.attention == nil
      # In a turn, the terminal counts.
      assert got.last_activity_at == output

      :ok = stop(task)
      :ok = stop(task)

      {:ok, %{tasks: [listed]}} = Tools.call(coordinator, "list_tasks", %{})
      assert listed.attention == "stopped_without_report"
      # Idle, only the log counts.
      assert listed.last_activity_at == Sessions.last_event_at(task.id)
    end
  end

  describe "what the agents are told" do
    test "a worker is told that plain text reaches nobody", %{task: task} do
      instructions = Joseph.Harness.context(Sessions.get_session(task.id)).instructions

      assert instructions =~ "Nobody reads your terminal."
      assert instructions =~ "Every turn of yours has to call"

      [tool] = for tool <- Tools.list(task), tool.name == "request_input", do: tool
      assert tool.description =~ "only way a question reaches anyone"
    end

    # Issue #226: "end with" read as "make it the last call", so agents
    # asked their question again after more work in the same turn.
    test "every harness says a turn calls one of the three, and a question stays open",
         %{task: task} do
      alias Joseph.Harness.{ClaudeCode, Codex, Copilot, OpenCode}

      session = Sessions.get_session(task.id)
      shared = Joseph.Harness.context(session).instructions

      for adapter <- [ClaudeCode, Codex, Copilot, OpenCode] do
        Code.ensure_loaded!(adapter)

        instructions =
          if function_exported?(adapter, :worker_instructions, 2),
            do: adapter.worker_instructions(session, shared),
            else: shared

        footer = if function_exported?(adapter, :brief, 1), do: adapter.brief("Fix it"), else: ""

        for text <- [instructions, footer] do
          refute text =~ ~r/turn of yours (must|has to) end with/, inspect(adapter)
          refute text =~ ~r/end your turn by/i, inspect(adapter)
        end

        assert instructions =~ ~r/stays\s+open/, inspect(adapter)
        if footer != "", do: assert(footer =~ ~r/stays\s+open/, inspect(adapter))
      end
    end

    test "Joseph is told what the reports mean" do
      instructions = Joseph.Coordinator.instructions()

      assert instructions =~ "stopped_without_report"
      assert instructions =~ "put the question to the user with notify_user"
      assert instructions =~ "task_stalled"
      assert instructions =~ "last_activity_at"
    end
  end
end
