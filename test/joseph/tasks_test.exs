defmodule Joseph.TasksTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Input, Session}
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    %{coordinator: coordinator}
  end

  defp start_running_task(coordinator) do
    {:ok, %Session{status: "running"} = task} =
      Tasks.start_task(coordinator, %{brief: "Fix ticket X", name: "fix-x"})

    task
  end

  defp last_input(session_id), do: session_id |> Sessions.list_inputs() |> List.last()

  describe "start_task/2" do
    test "creates a worker and starts its agent with the brief", %{coordinator: coordinator} do
      Joseph.Harness.Fake.observe()
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "Fix ticket X", name: "fix-x"})

      assert %Session{kind: "worker", status: "running", harness: "claude-code"} = task
      assert task.parent_id == coordinator.id
      assert task.origin == "session/" <> coordinator.id
      assert task.native_session_id == "native-" <> task.id

      assert [%Input{body: "Fix ticket X", state: "delivered", sender: sender}] =
               Sessions.list_inputs(task.id)

      assert sender == "session/" <> coordinator.id

      task_id = task.id
      assert_received {:harness, :start, ^task_id, "Fix ticket X"}
    end

    test "refuses a harness that is not configured", %{coordinator: coordinator} do
      assert {:error, {:unknown_harness, "codex"}} =
               Tasks.start_task(coordinator, %{brief: "a", harness: "codex"})

      assert Tasks.list_tasks() == []
    end

    test "launches the worker with the model and effort asked for", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", model: " opus ", effort: "high"})

      assert %Session{harness: "claude-code", model: "opus", effort: "high"} = task

      assert [%Event{type: "session_created", payload: created} | _] =
               Sessions.list_events(task.id)

      assert %{"model" => "opus", "effort" => "high"} = created

      assert %Event{payload: %{"model" => "opus", "effort" => "high"}} =
               Enum.find(Sessions.list_events(task.id), &(&1.type == "harness_started"))
    end

    test "leaves to the harness what is not asked for", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", effort: "low"})
      assert %Session{model: nil, effort: "low"} = task

      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", model: "default", effort: ""})
      assert %Session{model: nil, effort: nil} = task
    end

    test "takes a full model name", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", model: "claude-opus-5-5"})
      assert task.model == "claude-opus-5-5"
    end

    test "refuses a model or an effort the harness does not take", %{coordinator: coordinator} do
      assert {:error, {:unsupported, :model, "claude-code", "gpt-9", _options} = refusal} =
               Tasks.start_task(coordinator, %{brief: "a", model: "gpt-9"})

      assert Joseph.Harness.refusal(refusal) =~ "Models: fable, opus, sonnet, haiku"

      assert {:error, {:unsupported, :effort, "claude-code", "extreme", _options} = refusal} =
               Tasks.start_task(coordinator, %{brief: "a", model: "opus", effort: "extreme"})

      assert Joseph.Harness.refusal(refusal) =~ "Effort levels: low, medium, high, xhigh, max"

      assert Tasks.list_tasks() == []
      assert Joseph.Repo.aggregate(Joseph.Workspaces.Workspace, :count) == 0
    end
  end

  describe "list_tasks/1 and get_task/2" do
    test "never include the coordinator", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})

      assert Enum.map(Tasks.list_tasks(), & &1.id) == [task.id]
      assert Tasks.list_tasks(status: "idle") == []
      assert {:error, :not_found} = Tasks.get_task(coordinator.id)
      assert {:error, :not_found} = Tasks.get_task("not-a-uuid")
    end

    test "get_task returns the most recent events", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})

      assert {:ok, %Session{}, [%Event{type: "policy_decision"}]} =
               Tasks.get_task(task.id, events: 1)
    end
  end

  describe "send_to_task/4, cancel_task/3 and archive_task/3" do
    test "act on tasks and refuse the coordinator", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})

      assert {:ok, %Input{seq: 2}} =
               Tasks.send_to_task(coordinator, task.id, "also b", %{idempotency_key: "k"})

      assert {:ok, %Input{seq: 2}} =
               Tasks.send_to_task(coordinator, task.id, "also b", %{idempotency_key: "k"})

      assert {:ok, %Session{status: "cancelled"}} = Tasks.cancel_task(coordinator, task.id)
      assert {:ok, %Session{status: "archived"}} = Tasks.archive_task(coordinator, task.id)

      assert {:error, :not_found} = Tasks.cancel_task(coordinator, coordinator.id)
      assert {:error, :not_found} = Tasks.send_to_task(coordinator, coordinator.id, "hi")
    end
  end

  describe "worker reporting" do
    test "report_progress writes an event on the worker's own log", %{coordinator: coordinator} do
      task = start_running_task(coordinator)

      assert {:ok, %Event{type: "progress", payload: %{"message" => "halfway"}}} =
               Tasks.report_progress(task, "halfway")
    end

    test "request_input waits and passes the question to the coordinator",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)

      assert {:ok, %Session{status: "waiting_input"}} =
               Tasks.request_input(task, "Which branch?")

      input = last_input(coordinator.id)
      assert input.sender == "session/" <> task.id

      assert %{"type" => "input_requested", "payload" => %{"question" => "Which branch?"}} =
               Jason.decode!(input.body)

      # The answer is delivered at once, because the task is waiting for it.
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "main")
      assert Sessions.get_session(task.id).status == "running"
    end

    test "complete_task finishes the task and reports the summary once",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      summary = %{outcome: "Fixed", changes: ["a.ex"], artefacts: [], needs_attention: []}

      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, summary)
      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, summary)

      events = Sessions.list_events(task.id)
      assert Enum.count(events, &(&1.type == "task_completed")) == 1

      reports =
        coordinator.id
        |> Sessions.list_inputs()
        |> Enum.map(&Jason.decode!(&1.body))

      assert [%{"type" => "task_completed", "task" => %{"name" => "fix-x"}, "payload" => payload}] =
               reports

      assert payload["outcome"] == "Fixed"
      assert payload["changes"] == ["a.ex"]
    end

    test "fail_task ends the task as failed", %{coordinator: coordinator} do
      task = start_running_task(coordinator)

      assert {:ok, %Session{status: "failed"}} = Tasks.fail_task(task, "tests will not run")
      assert %{"type" => "task_failed"} = Jason.decode!(last_input(coordinator.id).body)
    end

    test "a task that has not started cannot complete" do
      task = create_session()

      assert {:error, {:invalid_transition, "queued", "completed"}} =
               Tasks.complete_task(task, %{outcome: "done"})
    end
  end
end
