defmodule Joseph.FailedAndBlockedTurnTest do
  @moduledoc """
  A turn that ends in an error is reported upstream at once, and so is an
  agent that waits at a prompt in its terminal.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  # Not a usage limit: a task stopped by one waits for the reset, which
  # test/joseph/tasks/resets_test.exs covers.
  @overloaded %{
    "error" => "server_error",
    "last_assistant_message" => "API Error: Overloaded"
  }

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    # The reminder for a stop without a report is on, to show that a failed
    # turn does not get one.
    Application.put_env(:joseph, :unreported_stop_grace, 0)
    on_exit(fn -> Application.put_env(:joseph, :unreported_stop_grace, nil) end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Fix the CI", name: "ci-failures"})
    assert_receive {:harness, :start, _, "Fix the CI"}

    %{coordinator: coordinator, task: task}
  end

  defp reports(coordinator) do
    for input <- Sessions.list_inputs(coordinator.id), do: Jason.decode!(input.body)
  end

  defp events(task, type) do
    for %{type: ^type} = event <- Sessions.list_events(task.id), do: event.payload
  end

  defp action(payload), do: payload["action"] || payload[:action]

  describe "a turn that ends in an error" do
    test "is reported upstream at once, with the error, and the worker is sent nothing",
         %{coordinator: coordinator, task: task} do
      assert :ok = Sessions.signal(task.id, "turn_failed", @overloaded)

      assert [report] = reports(coordinator)
      assert report["type"] == "turn_failed"
      assert report["task"] == %{"id" => task.id, "name" => "ci-failures"}

      assert report["payload"] == %{
               "error" => "server_error",
               "message" => "API Error: Overloaded",
               "times" => 1
             }

      assert %Session{status: "idle", attention: "turn_failed"} = Sessions.get_session(task.id)
      assert [payload] = events(task, "turn_failed")
      assert action(payload) == "reported"

      refute_receive {:harness, :send, _, _}, 50
      assert events(task, "stopped_without_report") == []
    end

    test "is reported once, however often the turn fails, until upstream sends a message",
         %{coordinator: coordinator, task: task} do
      :ok = Sessions.signal(task.id, "turn_failed", @overloaded)

      # Someone at the terminal tries again, and it fails again.
      :ok = Sessions.signal(task.id, "turn_started")
      :ok = Sessions.signal(task.id, "turn_failed", @overloaded)

      assert [_one] = reports(coordinator)
      assert Enum.map(events(task, "turn_failed"), &action/1) == ["reported", "noted"]
      assert Sessions.get_session(task.id).attention == "turn_failed"

      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "Carry on from where you stopped.")
      assert_receive {:harness, :send, _, "Carry on from where you stopped."}
      assert %Session{status: "running", attention: nil} = Sessions.get_session(task.id)

      :ok = Sessions.signal(task.id, "turn_failed", @overloaded)

      assert [_first, second] = reports(coordinator)
      assert second["payload"]["times"] == 2
    end

    test "after a reminder is still reported, and the worker is not reminded again",
         %{coordinator: coordinator, task: task} do
      :ok = Sessions.signal(task.id, "turn_ended", %{"last_assistant_message" => "Shall I?"})
      assert_receive {:harness, :send, _, nudge}
      assert nudge =~ "request_input"

      :ok = Sessions.signal(task.id, "turn_failed", @overloaded)

      assert [%{"type" => "turn_failed"}] = reports(coordinator)
      refute_receive {:harness, :send, _, _}, 50
    end

    test "hands over a message that was waiting for the worker",
         %{coordinator: coordinator, task: task} do
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "Also check the linter.")
      :ok = Sessions.signal(task.id, "turn_failed", @overloaded)

      assert_receive {:harness, :send, _, "Also check the linter."}
      assert %Session{status: "running", attention: nil} = Sessions.get_session(task.id)
      assert [%{"type" => "turn_failed"}] = reports(coordinator)
    end

    test "carries on without the text when the harness gives none",
         %{coordinator: coordinator, task: task} do
      :ok = Sessions.signal(task.id, "turn_failed", nil)

      assert [report] = reports(coordinator)
      # A field with nothing in it is left out of the report.
      assert report["payload"] == %{"times" => 1}
    end

    test "of Joseph's shows the user the error", %{coordinator: coordinator} do
      :ok = Sessions.signal(coordinator.id, "turn_ended", %{})
      {:ok, _} = Sessions.send_input(coordinator.id, %{body: "How are things?", sender: "user"})
      assert Sessions.get_session(coordinator.id).status == "running"

      :ok = Sessions.signal(coordinator.id, "turn_failed", @overloaded)

      assert %Session{status: "idle", attention: "turn_failed"} =
               Sessions.get_session(coordinator.id)

      assert [notified] = events(coordinator, "user_notified")
      assert (notified["message"] || notified[:message]) == "API Error: Overloaded"
    end

    test "lets a session that had already finished go", %{task: task} do
      {:ok, _} = Tasks.complete_task(Sessions.get_session(task.id), %{outcome: "Done."})
      assert :ok = Sessions.signal(task.id, "turn_failed", @overloaded)

      assert_receive {:harness, :stop, _, _}
      assert Sessions.get_session(task.id).status == "completed"
      assert events(task, "turn_failed") == []
    end
  end

  describe "an agent that waits at a prompt in its terminal" do
    @prompt %{"waiting" => "permission_prompt", "message" => "Claude needs your permission"}
    @screen " Do you want to create outside.txt?\n ❯ 1. Yes\n   2. No"

    test "is reported upstream, with what the harness said and the end of the screen",
         %{coordinator: coordinator, task: task} do
      Fake.tail(@screen)
      assert :ok = Sessions.signal(task.id, "notification", @prompt)

      assert [report] = reports(coordinator)
      assert report["type"] == "task_blocked"
      assert report["task"]["id"] == task.id

      assert report["payload"] == %{
               "kind" => "permission_prompt",
               "message" => "Claude needs your permission",
               "screen" => @screen
             }

      assert %Session{status: "running", attention: "blocked"} = Sessions.get_session(task.id)
      assert [_] = events(task, "harness_notification")
    end

    test "is reported once in a turn for each kind of prompt",
         %{coordinator: coordinator, task: task} do
      :ok = Sessions.signal(task.id, "notification", @prompt)
      :ok = Sessions.signal(task.id, "notification", @prompt)
      assert [_one] = reports(coordinator)

      :ok = Sessions.signal(task.id, "notification", %{"waiting" => "elicitation_dialog"})
      assert [_one, _two] = reports(coordinator)

      :ok = Sessions.signal(task.id, "turn_ended", %{})
      assert Sessions.get_session(task.id).attention == nil
    end

    test "is not reported for a notification that means something else",
         %{coordinator: coordinator, task: task} do
      :ok = Sessions.signal(task.id, "notification", %{"message" => "Signed in"})

      assert reports(coordinator) == []
      assert Sessions.get_session(task.id).attention == nil
      assert [_] = events(task, "harness_notification")
    end

    test "is not reported while a permission request is open for someone to answer",
         %{coordinator: coordinator, task: task} do
      asker =
        Task.async(fn -> Sessions.request_permission(task.id, %{"tool_name" => "Write"}) end)

      wait_until(fn -> Sessions.get_session(task.id).status == "waiting_input" end)
      :ok = Sessions.signal(task.id, "notification", @prompt)

      assert reports(coordinator) == []
      assert events(task, "blocked") == []
      Task.shutdown(asker, :brutal_kill)
    end

    test "is not reported when the session is not in a turn",
         %{coordinator: coordinator, task: task} do
      {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Which branch?")
      before = length(reports(coordinator))

      :ok = Sessions.signal(task.id, "notification", @prompt)

      assert length(reports(coordinator)) == before
      assert events(task, "blocked") == []
    end

    defp wait_until(fun, attempts \\ 500) do
      cond do
        fun.() -> :ok
        attempts == 0 -> flunk("the condition never held")
        true -> Process.sleep(10) && wait_until(fun, attempts - 1)
      end
    end
  end

  describe "an agent whose screen shows a prompt" do
    # Codex has no notification for a prompt, so the server reads its screen
    # on the regular check of the session.
    defp check(task) do
      [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, task.id)
      send(pid, :check_agent)
      Sessions.pending_permissions(task.id)
    end

    test "is reported upstream once two checks in a row have seen it",
         %{coordinator: coordinator, task: task} do
      Fake.waits_at("trust_prompt", "Trust this folder?")
      Fake.tail("  Trust this folder?\n› 1. Trust and continue")

      check(task)
      assert reports(coordinator) == []

      check(task)
      assert [report] = reports(coordinator)
      assert report["type"] == "task_blocked"

      assert report["payload"] == %{
               "kind" => "trust_prompt",
               "message" => "Trust this folder?",
               "screen" => "  Trust this folder?\n› 1. Trust and continue"
             }

      assert Sessions.get_session(task.id).attention == "blocked"

      # The same prompt is not reported again in the turn.
      check(task)
      check(task)
      assert [_] = reports(coordinator)
    end

    test "is reported for a session still starting, before its first turn",
         %{coordinator: coordinator} do
      # A session started with no brief stays `starting` until its agent is ready.
      task = create_session(%{harness: "claude-code", parent_id: coordinator.id})
      assert {:ok, %Session{status: "starting"}} = Sessions.start(task.id)
      Fake.waits_at("trust_prompt")
      check(task)
      check(task)
      assert [%{"type" => "task_blocked"}] = reports(coordinator)
    end

    test "is not reported when it went away between two checks",
         %{coordinator: coordinator, task: task} do
      Fake.waits_at("approval_prompt", "Would you like to run the following command?")
      check(task)
      Fake.waits_at(nil)
      check(task)
      Fake.waits_at("approval_prompt", "Would you like to run the following command?")
      check(task)
      assert reports(coordinator) == []
      assert events(task, "blocked") == []
    end

    test "is not reported while a permission request is open for someone to answer",
         %{coordinator: coordinator, task: task} do
      asker =
        Task.async(fn -> Sessions.request_permission(task.id, %{"tool_name" => "exec"}) end)

      wait_until(fn -> Sessions.get_session(task.id).status == "waiting_input" end)
      Fake.waits_at("approval_prompt")
      check(task)
      check(task)

      assert reports(coordinator) == []
      Task.shutdown(asker, :brutal_kill)
    end

    test "is not reported when the session is not in a turn",
         %{coordinator: coordinator, task: task} do
      {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Which branch?")
      before = length(reports(coordinator))

      Fake.waits_at("dialog")
      check(task)
      check(task)

      assert length(reports(coordinator)) == before
      assert events(task, "blocked") == []
    end
  end

  describe "the end of the screen in a report" do
    @token "ghp_R7xK2mQ9vL4pZ8wN3jH6tY1cF5bD0sA2gE7u"

    test "is masked before it is shortened, for a task that waits at a prompt",
         %{coordinator: coordinator, task: task} do
      # A cut to the last 4,000 characters of the screen as it is would
      # fall inside the token and leave its end, which no rule knows.
      screen =
        String.duplicate("x", 200) <>
          "\n$ cat .env\nGH_TOKEN=#{@token}\nDB_PASSWORD=hunter2-Xq9\n" <>
          String.duplicate("y", 3_950)

      Fake.tail(screen)

      assert :ok =
               Sessions.signal(task.id, "notification", %{
                 "waiting" => "permission_prompt",
                 "message" => "Allow curl -H 'Authorization: Bearer #{@token}'?"
               })

      assert [report] = reports(coordinator)
      assert report["type"] == "task_blocked"
      # The report, and the event the task's log keeps of it.
      text = Jason.encode!(report) <> inspect(events(task, "blocked"))
      refute text =~ @token
      refute text =~ "F5bD0sA2gE7u"
      refute text =~ "hunter2"
      assert report["payload"]["screen"] =~ "GH_TOKEN=[redacted]\nDB_PASSWORD=[redacted]"
    end

    test "and a failed turn's message are masked before they are shortened",
         %{coordinator: coordinator, task: task} do
      message = "API Error: 400 for request with Authorization: Bearer #{@token}"

      :ok =
        Sessions.signal(task.id, "turn_failed", %{
          "error" => "invalid_request",
          "last_assistant_message" => message
        })

      assert [report] = reports(coordinator)
      assert report["type"] == "turn_failed"
      text = Jason.encode!(report) <> inspect(events(task, "turn_failed"))
      refute text =~ @token
      assert report["payload"]["message"] =~ "[redacted]"
    end

    test "is masked for a task whose turn has stalled", %{coordinator: coordinator, task: task} do
      Application.put_env(:joseph, :stall_after, 40)
      on_exit(fn -> Application.put_env(:joseph, :stall_after, nil) end)

      Fake.output_at(DateTime.add(DateTime.utc_now(), -900, :second))
      Fake.tail("$ echo $TOKEN\n#{@token}\n$ ")
      Process.sleep(60)

      [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, task.id)
      send(pid, :check_agent)
      Sessions.pending_permissions(task.id)

      assert [report] = reports(coordinator)
      assert report["type"] == "task_stalled"
      refute Jason.encode!(report) =~ @token
      refute inspect(events(task, "stalled")) =~ @token
      assert report["payload"]["screen"] =~ "[redacted]"
    end
  end

  describe "a stalled turn" do
    test "is reported with the end of the screen", %{coordinator: coordinator, task: task} do
      Application.put_env(:joseph, :stall_after, 40)
      on_exit(fn -> Application.put_env(:joseph, :stall_after, nil) end)

      Fake.output_at(DateTime.add(DateTime.utc_now(), -900, :second))
      Fake.tail(" Do you trust the files in this folder?")
      Process.sleep(60)

      [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, task.id)
      send(pid, :check_agent)
      Sessions.pending_permissions(task.id)

      assert [report] = reports(coordinator)
      assert report["type"] == "task_stalled"
      assert report["payload"]["screen"] == " Do you trust the files in this folder?"
    end
  end

  describe "what the agents are told" do
    test "a worker is told not to use a dialog", %{task: task} do
      instructions = Joseph.Harness.context(Sessions.get_session(task.id)).instructions
      assert instructions =~ "A question dialog or a plan put up for approval"
    end

    test "Joseph is told what the new reports mean" do
      instructions = Joseph.Coordinator.instructions()

      assert instructions =~ "A turn_failed report means"
      assert instructions =~ "A task_blocked report means"
    end
  end
end
