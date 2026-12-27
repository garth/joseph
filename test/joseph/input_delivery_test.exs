defmodule Joseph.InputDeliveryTest do
  @moduledoc """
  What happens to input for a task that is in the middle of a turn: it
  reaches the agent, or the sender is told that it did not.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Session}
  alias Joseph.Tasks

  @repo "app"

  setup do
    stop_sessions_on_exit()
    Fake.observe()

    root = Path.join(System.tmp_dir!(), "joseph-delivery-#{System.unique_integer([:positive])}")
    repo = Path.join(root, "app")
    File.mkdir_p!(repo)

    for args <- [
          ["init", "--quiet", "--initial-branch=main"],
          ["commit", "--quiet", "--allow-empty", "-m", "first"]
        ] do
      {_, 0} =
        System.cmd(
          "git",
          ["-c", "user.name=Test", "-c", "user.email=test@example.com" | args],
          cd: repo,
          stderr_to_stdout: true
        )
    end

    paths = Application.get_env(:joseph, :paths)

    Application.put_env(
      :joseph,
      :paths,
      Keyword.merge(paths,
        workspaces: Path.join(root, "workspaces"),
        config: Path.join(root, "config")
      )
    )

    Application.put_env(:joseph, :repos, %{@repo => repo})

    on_exit(fn ->
      Application.put_env(:joseph, :paths, paths)
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(root)
    end)

    %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp task(coordinator, attrs \\ %{}) do
    {:ok, %Session{status: "running"} = task} =
      Tasks.start_task(coordinator, Map.merge(%{brief: "the brief", name: "work"}, attrs))

    task_id = task.id
    assert_received {:harness, :start, ^task_id, "the brief"}
    task
  end

  defp on_branch, do: %{workspace: %{type: "repo", repo: @repo, branch: "one"}}

  defp inputs(session), do: Sessions.list_inputs(session.id)
  defp status(session), do: Sessions.get_session(session.id).status
  defp types(session), do: session.id |> Sessions.list_events() |> Enum.map(& &1.type)

  # What Joseph has been sent, newest last, as decoded reports.
  defp reports(coordinator) do
    for %Input{body: body} <- inputs(coordinator),
        {:ok, %{"type" => _} = report} <- [Jason.decode(body)],
        do: report
  end

  defp complete(task, outcome \\ "done"),
    do: task |> Tasks.complete_task(%{outcome: outcome}) |> shown(task)

  describe "a harness that takes input only between turns" do
    test "a message for a busy task is not lost when the task completes straight afterwards",
         %{coordinator: coordinator} do
      task = task(coordinator)
      {:ok, %Input{state: "queued"}} = Tasks.send_to_task(coordinator, task.id, "one more thing")

      # The completion is refused, and the refusal hands over the message.
      assert {:error, {:unread_input, [%Input{body: "one more thing"}]}} = complete(task)
      assert status(task) == "running"
      assert [_brief, %Input{body: "one more thing", state: "delivered"}] = inputs(task)
      assert "completion_refused" in types(task)

      # With nothing left unread, the task completes.
      assert {:ok, %Session{status: "completed"}} = complete(task, "done, and the other thing")
      assert Enum.all?(inputs(task), &(&1.state == "delivered"))
    end

    test "messages in an answer that never reached the agent are given again",
         %{coordinator: coordinator} do
      task = task(coordinator)
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "one more thing")
      before = Sessions.list_events(task.id)

      # Refused twice, and neither answer is known to have arrived.
      for _ <- 1..2 do
        assert {:error, {:unread_input, [%Input{seq: seq, body: "one more thing"}]}} =
                 Tasks.complete_task(task, %{outcome: "done"})

        assert seq == 2
      end

      assert status(task) == "running"
      assert [_brief, %Input{state: "queued"}] = inputs(task)
      assert Sessions.list_events(task.id) == before
    end

    test "only the messages the agent was shown count as delivered",
         %{coordinator: coordinator} do
      task = task(coordinator)
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "first")
      refused = Tasks.complete_task(task, %{outcome: "done"})
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "second")
      shown(refused, task)

      assert [_brief, %Input{state: "delivered"}, %Input{state: "queued"}] = inputs(task)
      assert {:error, {:unread_input, [%Input{body: "second"}]}} = complete(task)

      # Said again, it records nothing more.
      before = Sessions.list_events(task.id)
      shown(refused, task)
      assert Sessions.list_events(task.id) == before
      assert {:ok, %Session{status: "completed"}} = complete(task)
    end

    test "the same holds for a brief that joined the task", %{coordinator: coordinator} do
      task = task(coordinator, on_branch())

      assert {:ok, %{decision: "joined", task: joined, input: %Input{state: "queued"}}} =
               Tasks.delegate(coordinator, Map.put(on_branch(), :brief, "a second brief"))

      assert joined.id == task.id

      assert {:error, {:unread_input, [%Input{body: "a second brief"}]}} = complete(task)
      assert status(task) == "running"
      assert {:ok, %Session{status: "completed"}} = complete(task)
      assert [_brief, %Input{body: "a second brief", state: "delivered"}] = inputs(task)
    end

    test "the worker reads the messages in what complete_task answers",
         %{coordinator: coordinator} do
      task = task(coordinator)
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "first\nsecond line")
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "another")

      assert {:error, message} =
               task |> Tools.call("complete_task", %{"outcome" => "done"}) |> shown(task)

      assert message =~ "not completed"
      assert message =~ "first\nsecond line"
      assert message =~ "another"

      assert {:ok, %{task: %{status: "completed"}}} =
               Tools.call(task, "complete_task", %{"outcome" => "done"})
    end

    test "a message waits for the turn to end, and then goes to the agent",
         %{coordinator: coordinator} do
      task = task(coordinator)
      task_id = task.id
      {:ok, %Input{state: "queued"}} = Tasks.send_to_task(coordinator, task.id, "next")
      refute_received {:harness, _, ^task_id, "next"}

      :ok = Sessions.signal(task.id, "turn_ended")
      assert_received {:harness, :send, ^task_id, "next"}
      assert [_brief, %Input{state: "delivered"}] = inputs(task)
    end

    test "a message an idle agent cannot take now stays queued and is tried again",
         %{coordinator: coordinator} do
      task = task(coordinator)
      task_id = task.id
      :ok = Sessions.signal(task.id, "turn_ended")
      assert status(task) == "idle"

      Fake.hold_send(:dialog)
      assert {:ok, %Input{state: "queued"}} = Tasks.send_to_task(coordinator, task.id, "later")
      assert_received {:harness, :send, ^task_id, "later"}
      assert status(task) == "idle"
      assert "input_held" in types(task)

      # Tried again at the next check, quietly.
      send(GenServer.whereis(Sessions.Server.via(task_id)), :check_agent)
      assert_receive {:harness, :send, ^task_id, "later"}
      assert Enum.count(types(task), &(&1 == "input_held")) == 1

      Fake.hold_send(nil)
      send(GenServer.whereis(Sessions.Server.via(task_id)), :check_agent)
      assert_receive {:harness, :send, ^task_id, "later"}
      _ = :sys.get_state(GenServer.whereis(Sessions.Server.via(task_id)))
      assert [_brief, %Input{body: "later", state: "delivered"}] = inputs(task)
      assert status(task) == "running"
    end
  end

  describe "a task that has to be resumed while the policy cannot be read" do
    test "keeps its message queued, says why, and takes it once the policy is mended",
         %{coordinator: coordinator} do
      task = task(coordinator)
      task_id = task.id
      :ok = Sessions.signal(task.id, "turn_ended")
      Fake.exited(true)
      Fake.refuse_resume({:invalid_policy, ["connectors must be a list"]})

      assert {:ok, %Input{state: "queued"}} = Tasks.send_to_task(coordinator, task.id, "later")
      assert_received {:harness, :resume, ^task_id, "later"}
      assert status(task) == "idle"

      assert [%{"reason" => "policy"}] =
               for(e <- Sessions.list_events(task_id), e.type == "input_held", do: e.payload)

      refute "harness_error" in types(task)

      Fake.refuse_resume(nil)
      send(GenServer.whereis(Sessions.Server.via(task_id)), :check_agent)
      assert_receive {:harness, :resume, ^task_id, "later"}
      _ = :sys.get_state(GenServer.whereis(Sessions.Server.via(task_id)))
      assert [_brief, %Input{body: "later", state: "delivered"}] = inputs(task)
      assert status(task) == "running"
    end
  end

  test "a task keeps its message queued while the machine's settings switch its gate off",
       %{coordinator: coordinator} do
    task = task(coordinator)
    :ok = Sessions.signal(task.id, "turn_ended")
    Fake.exited(true)
    Fake.refuse_resume({:gate_off, ["settings.json: disableAllHooks"]})

    assert {:ok, %Input{state: "queued"}} = Tasks.send_to_task(coordinator, task.id, "later")

    assert [%{"reason" => "gate_off"}] =
             for(e <- Sessions.list_events(task.id), e.type == "input_held", do: e.payload)

    assert JosephWeb.JosephComponents.waiting_reason("gate_off") =~ "Claude Code"
    Fake.refuse_resume(nil)
  end

  describe "a harness that takes input during a turn" do
    setup do
      Fake.mid_turn(true)
      :ok
    end

    test "a message goes to the agent straight away", %{coordinator: coordinator} do
      task = task(coordinator)
      task_id = task.id

      assert {:ok, %Input{state: "sent"}} = Tasks.send_to_task(coordinator, task.id, "also this")
      assert_received {:harness, :interject, ^task_id, "also this"}
      assert status(task) == "running"
      assert "input_sent" in types(task)
    end

    test "so does a brief that joins the task", %{coordinator: coordinator} do
      task = task(coordinator, on_branch())
      task_id = task.id

      assert {:ok, %{decision: "joined", input: %Input{state: "sent"}}} =
               Tasks.delegate(coordinator, Map.put(on_branch(), :brief, "a second brief"))

      assert_received {:harness, :interject, ^task_id, "a second brief"}
    end

    test "the end of the turn settles it as delivered", %{coordinator: coordinator} do
      task = task(coordinator)
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "also this")

      :ok = Sessions.signal(task.id, "turn_ended")
      assert [_brief, %Input{state: "delivered"}] = inputs(task)
      assert status(task) == "idle"
      assert {:ok, %Session{status: "completed"}} = complete(task)
    end

    test "a task that completes before the agent can have read it is held back once",
         %{coordinator: coordinator} do
      task = task(coordinator)
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "also this")

      assert {:error, {:unread_input, [%Input{body: "also this"}]}} = complete(task)
      assert status(task) == "running"
      assert {:ok, %Session{status: "completed"}} = complete(task)
    end

    test "a retry with the same key reaches the agent once", %{coordinator: coordinator} do
      task = task(coordinator)
      task_id = task.id
      opts = %{idempotency_key: "k1"}

      assert {:ok, %Input{seq: 2, state: "sent"}} =
               Tasks.send_to_task(coordinator, task.id, "once", opts)

      assert {:ok, %Input{seq: 2, state: "sent"}} =
               Tasks.send_to_task(coordinator, task.id, "once", opts)

      assert_received {:harness, :interject, ^task_id, "once"}
      refute_received {:harness, :interject, ^task_id, "once"}
      assert length(inputs(task)) == 2
    end

    test "nothing goes in while a permission prompt is showing", %{coordinator: coordinator} do
      task = task(coordinator)
      task_id = task.id

      asking =
        Elixir.Task.async(fn -> Sessions.request_permission(task_id, %{tool_name: "Bash"}) end)

      [request] = wait_for_permissions(task_id)

      assert {:ok, %Input{state: "queued"}} = Tasks.send_to_task(coordinator, task.id, "wait")
      refute_received {:harness, :interject, ^task_id, _}

      :ok = Sessions.answer_permission(task_id, request.seq, :allow)
      assert {:ok, %{behavior: "allow"}} = Elixir.Task.await(asking)

      assert_received {:harness, :interject, ^task_id, "wait"}
      assert [_brief, %Input{state: "sent"}] = inputs(task)
    end

    test "a message the agent cannot take now stays queued and is tried again",
         %{coordinator: coordinator} do
      Fake.hold(:dialog)
      task = task(coordinator)
      task_id = task.id

      assert {:ok, %Input{state: "queued"}} = Tasks.send_to_task(coordinator, task.id, "later")
      assert_received {:harness, :interject, ^task_id, "later"}
      assert "input_held" in types(task)

      Fake.hold(nil)
      send(GenServer.whereis(Sessions.Server.via(task_id)), :check_agent)
      assert {:ok, %Input{state: "sent"}} = Tasks.send_to_task(coordinator, task.id, "second")

      assert_received {:harness, :interject, ^task_id, "later"}
      assert_received {:harness, :interject, ^task_id, "second"}
      assert Enum.count(types(task), &(&1 == "input_held")) == 1
    end

    test "after a restart that finds the agent gone, what it may not have read is sent again",
         %{coordinator: coordinator} do
      task = task(coordinator)
      task_id = task.id
      {:ok, %Input{state: "sent"}} = Tasks.send_to_task(coordinator, task.id, "also this")

      # Stopped and started by hand: a kill would count against the few
      # restarts the supervisor allows, which other tests use as well.
      Fake.exited(true)
      pid = GenServer.whereis(Sessions.Server.via(task_id))
      :ok = DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)
      # The registry drops the old process a moment after it stops.
      wait_until(fn -> Registry.lookup(Joseph.Sessions.Registry, task_id) == [] end)
      {:ok, pid} = Sessions.ensure_started(task_id)

      assert_receive {:harness, :resume, ^task_id, "also this"}, 1_000
      # The message comes from inside the resume, before the session marks
      # the input as delivered. A call is answered after that.
      :sys.get_state(pid)
      assert [_brief, %Input{state: "delivered"}] = inputs(task)
      assert "input_requeued" in types(task)
    end

    test "when the agent has gone, the task fails and the sender is told which message was lost",
         %{coordinator: coordinator} do
      Fake.fail([:interject])
      task = task(coordinator)

      assert {:ok, %Input{state: "undelivered"}} =
               Tasks.send_to_task(coordinator, task.id, "too late", %{idempotency_key: "k9"})

      assert status(task) == "failed"
      assert "input_undelivered" in types(task)

      assert %{
               "type" => "input_undelivered",
               "task" => %{"id" => id},
               "payload" => %{
                 "reason" => "failed",
                 "inputs" => [%{"body" => "too late", "idempotency_key" => "k9", "seq" => 2}]
               }
             } = Enum.find(reports(coordinator), &(&1["type"] == "input_undelivered"))

      assert id == task.id
    end
  end

  describe "a task that ends with input it never took" do
    test "fail_task tells the sender", %{coordinator: coordinator} do
      task = task(coordinator)
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "unread")

      assert {:ok, %Session{status: "failed"}} = Tasks.fail_task(task, "could not")
      assert [_brief, %Input{state: "undelivered"}] = inputs(task)

      assert [%{"payload" => %{"inputs" => [%{"body" => "unread"}]}}] =
               Enum.filter(reports(coordinator), &(&1["type"] == "input_undelivered"))
    end

    # Review of PR #172, finding 2: the bodies went upstream as stored, to
    # whichever conversation of Joseph's was open by then.
    test "only the sender's own input goes back as written; any other is masked",
         %{coordinator: coordinator} do
      task = task(coordinator)
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "mine, password: hunter2")

      {:ok, _} =
        Sessions.send_input(task.id, %{body: "the user's, password: hunter3", sender: "user"})

      {:ok, _} =
        Sessions.send_input(task.id, %{
          body: "an old conversation's, password: hunter4",
          sender: "session/#{Ecto.UUID.generate()}",
          idempotency_key: "key password: hunter5"
        })

      assert {:ok, %Session{status: "failed"}} = Tasks.fail_task(task, "could not")

      assert [%{"payload" => %{"inputs" => [mine, users, old]}}] =
               Enum.filter(reports(coordinator), &(&1["type"] == "input_undelivered"))

      assert mine["body"] == "mine, password: hunter2"
      assert users["body"] == "the user's, password: [redacted]"
      assert old["body"] == "an old conversation's, password: [redacted]"
      refute Jason.encode!(old) =~ "hunter"
      assert %{"seq" => _, "was" => "queued"} = old
    end

    test "an agent that dies in its turn does the same", %{coordinator: coordinator} do
      task = task(coordinator)
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "unread")

      Fake.exited(true)
      pid = GenServer.whereis(Sessions.Server.via(task.id))
      send(pid, :check_agent)
      :sys.get_state(pid)

      assert status(task) == "failed"
      assert [_brief, %Input{state: "undelivered"}] = inputs(task)
      assert Enum.any?(reports(coordinator), &(&1["type"] == "input_undelivered"))
    end

    test "a cancel by someone else tells the sender; the sender's own cancel does not",
         %{coordinator: coordinator} do
      mine = task(coordinator)
      {:ok, _} = Tasks.send_to_task(coordinator, mine.id, "unread")
      {:ok, _} = Tasks.cancel_task(coordinator, mine.id)
      assert [_brief, %Input{state: "cancelled"}] = inputs(mine)
      refute Enum.any?(reports(coordinator), &(&1["type"] == "input_undelivered"))

      theirs = task(coordinator)
      {:ok, _} = Tasks.send_to_task(coordinator, theirs.id, "unread")
      {:ok, _} = Sessions.cancel(theirs.id, %{sender: "user"})

      assert [%{"payload" => %{"reason" => "cancelled", "inputs" => [%{"body" => "unread"}]}}] =
               Enum.filter(reports(coordinator), &(&1["type"] == "input_undelivered"))
    end
  end

  describe "what Joseph can see" do
    test "send_to_task says whether the message was delivered", %{coordinator: coordinator} do
      task = task(coordinator)
      :ok = Sessions.signal(task.id, "turn_ended")

      assert {:ok, %{input: %{state: "delivered", seq: 2}}} =
               Tools.call(coordinator, "send_to_task", %{"task_id" => task.id, "body" => "go on"})

      assert {:ok, %{input: %{state: "queued", seq: 3}}} =
               Tools.call(coordinator, "send_to_task", %{"task_id" => task.id, "body" => "more"})
    end

    test "start_task shows the joined brief, and get_task lists the task's inputs",
         %{coordinator: coordinator} do
      task = task(coordinator, on_branch())

      assert {:ok, %{decision: "joined", input: %{state: "queued", seq: 2}}} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "a second brief",
                 "workspace" => %{"type" => "repo", "repo" => @repo, "branch" => "one"}
               })

      assert {:ok, %{inputs: [%{seq: 1, state: "delivered"}, %{seq: 2, state: "queued"}]}} =
               Tools.call(coordinator, "get_task", %{"task_id" => task.id})
    end
  end

  defp wait_until(fun, tries \\ 1_000) do
    unless fun.() do
      if tries == 0, do: flunk("the wait ran out")
      Process.sleep(5)
      wait_until(fun, tries - 1)
    end
  end

  defp wait_for_permissions(session_id, tries \\ 500) do
    case Sessions.pending_permissions(session_id) do
      [] when tries > 0 ->
        Process.sleep(10)
        wait_for_permissions(session_id, tries - 1)

      requests ->
        requests
    end
  end
end
