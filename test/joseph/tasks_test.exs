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

  # The payloads of the task's input_requested events, oldest first.
  defp questions(task_id) do
    for %{type: "input_requested", payload: payload} <- Sessions.list_events(task_id),
        do: payload
  end

  defp input(session_id, seq),
    do: session_id |> Sessions.list_inputs() |> Enum.find(&(&1.seq == seq))

  # Sends `body` as the answer to the question `task` waits at.
  defp answer(caller, task, body) do
    %{seq: seq} = task.id |> Sessions.get_session() |> Sessions.open_question()
    Tasks.send_to_task(caller, task.id, body, %{question: seq})
  end

  # The payloads of the input_requested reports Joseph was sent, oldest first.
  defp question_reports(coordinator_id) do
    for input <- Sessions.list_inputs(coordinator_id),
        %{"type" => "input_requested", "payload" => payload} <- [Jason.decode!(input.body)],
        do: payload
  end

  defp wait_for(fun, attempts \\ 500) do
    case fun.() do
      empty when empty in [nil, false, []] and attempts > 0 ->
        Process.sleep(10)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end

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
    test "never include Joseph", %{coordinator: coordinator} do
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
    test "act on tasks and refuse Joseph's own session", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})

      assert {:ok, %Input{seq: 2}} =
               Tasks.send_to_task(coordinator, task.id, "also b", %{idempotency_key: "k"})

      assert {:ok, %Input{seq: 2}} =
               Tasks.send_to_task(coordinator, task.id, "also b", %{idempotency_key: "k"})

      assert {:ok, %Session{status: "cancelled"}} = Tasks.cancel_task(coordinator, task.id)
      assert {:ok, %Session{status: "archived"}} = Tasks.archive_task(coordinator, task.id)
      assert {:ok, %Session{status: "cancelled"}} = Tasks.unarchive_task(coordinator, task.id)

      assert {:error, :not_found} = Tasks.cancel_task(coordinator, coordinator.id)
      assert {:error, :not_found} = Tasks.unarchive_task(coordinator, coordinator.id)
      assert {:error, :not_found} = Tasks.send_to_task(coordinator, coordinator.id, "hi")
    end
  end

  describe "worker reporting" do
    test "report_progress writes an event on the worker's own log", %{coordinator: coordinator} do
      task = start_running_task(coordinator)

      assert {:ok, %Event{type: "progress", payload: %{"message" => "halfway"}}} =
               Tasks.report_progress(task, "halfway")
    end

    test "a routine progress note is sent to nobody", %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      before = Sessions.list_inputs(coordinator.id)

      assert {:ok, %Event{payload: %{"important" => false}}} =
               Tasks.report_progress(task, "tests written")

      assert {:ok, _} =
               Joseph.MCP.Tools.call(task, "report_progress", %{"message" => "tests pass"})

      assert Sessions.list_inputs(coordinator.id) == before
    end

    test "an important progress note goes upstream at once, once for each note",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      before = length(Sessions.list_inputs(coordinator.id))

      assert {:ok, %{event: %{seq: seq, payload: %{"important" => true}}}} =
               Joseph.MCP.Tools.call(task, "report_progress", %{
                 "message" => "The brief's importer does not exist, so I am building it.",
                 "details" => %{"files" => 12},
                 "important" => true
               })

      input = last_input(coordinator.id)
      assert input.sender == "session/" <> task.id
      assert input.idempotency_key == "task_progress:#{task.id}:#{seq}"

      assert %{
               "type" => "task_progress",
               "task" => %{"id" => task_id, "name" => "fix-x"},
               "payload" => %{
                 "message" => "The brief's importer does not exist, so I am building it.",
                 "details" => %{"files" => 12}
               }
             } = Jason.decode!(input.body)

      assert task_id == task.id
      assert length(Sessions.list_inputs(coordinator.id)) == before + 1

      # The task carries on: the note asks for nothing.
      assert %Session{status: "running", attention: nil} = Sessions.get_session(task.id)

      # A second important note is a report of its own.
      assert {:ok, _} = Tasks.report_progress(task, "Importer built.", nil, important: true)
      assert length(Sessions.list_inputs(coordinator.id)) == before + 2
    end

    test "latest_progress gives the last note of each session that has one",
         %{coordinator: coordinator} do
      one = start_running_task(coordinator)
      {:ok, two} = Tasks.start_task(coordinator, %{brief: "b", name: "two"})
      {:ok, silent} = Tasks.start_task(coordinator, %{brief: "c", name: "silent"})

      {:ok, _} = Tasks.report_progress(one, "first")
      {:ok, _} = Tasks.report_progress(one, "second")
      {:ok, _} = Tasks.report_progress(two, "only", nil, important: true)

      notes = Sessions.latest_progress([one.id, two.id, silent.id])

      assert %{payload: %{"message" => "second"}} = notes[one.id]
      assert %{payload: %{"message" => "only", "important" => true}} = notes[two.id]
      refute Map.has_key?(notes, silent.id)
      assert Sessions.latest_progress([]) == %{}
    end

    test "the instructions say where a progress note goes", %{coordinator: coordinator} do
      task = start_running_task(coordinator)

      joseph = Joseph.Coordinator.instructions()
      assert joseph =~ "task_stalled, task_progress"
      assert joseph =~ "A task_progress report is a progress note"
      assert joseph =~ ~r/one\s+or two lines/
      assert joseph =~ "Stay quiet"

      worker = Joseph.Harness.context(task).instructions
      assert worker =~ "Set important to true"
      assert worker =~ "latest note on the task's card and page"

      tool = Enum.find(Joseph.MCP.Tools.list(task), &(&1.name == "report_progress"))
      assert tool.description =~ "Set important to true"
      assert tool.inputSchema.properties.important.type == "boolean"
    end

    test "request_input waits and passes the question to Joseph",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)

      assert {:ok, %Session{status: "waiting_input"}} =
               Tasks.request_input(task, "Which branch?")

      input = last_input(coordinator.id)
      assert input.sender == "session/" <> task.id

      assert %{"type" => "input_requested", "payload" => %{"question" => "Which branch?"}} =
               Jason.decode!(input.body)

      # The answer is delivered at once, because the task is waiting for it.
      {:ok, _} = answer(coordinator, task, "main")
      assert Sessions.get_session(task.id).status == "running"
    end

    test "request_input repeated while the question is open is reported once",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)

      assert {:ok, %Session{status: "waiting_input"}} =
               Tasks.request_input(task, "Which branch?")

      # The task does more work in the same turn, then asks again.
      {:ok, _} = Tasks.report_progress(task, "Started the build meanwhile")

      assert {:ok, %Session{status: "waiting_input"}} =
               Tasks.request_input(task, "Which branch?")

      # Spacing alone does not make it another question.
      {:ok, _} = Tasks.request_input(task, " Which\n branch? \n")

      assert [%{"question" => "Which branch?"}] = questions(task.id)
      assert [%{"question" => "Which branch?"} = only] = question_reports(coordinator.id)
      refute Map.has_key?(only, "replaces_open_question")

      # Once answered, the same question is a new one and is reported again.
      {:ok, _} = answer(coordinator, task, "main")
      assert Sessions.get_session(task.id).status == "running"

      assert {:ok, %Session{status: "waiting_input"}} =
               Tasks.request_input(task, "Which branch?")

      assert length(questions(task.id)) == 2
      assert [_, second] = question_reports(coordinator.id)
      assert %{"question" => "Which branch?"} = second
      refute Map.has_key?(second, "replaces_open_question")
    end

    test "a different question while one is open replaces it",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)

      {:ok, _} = Tasks.request_input(task, "Which branch?")
      {:ok, _} = Tasks.request_input(task, "Which branch, and may I force push?")

      assert [_, %{"replaces_open_question" => true}] = questions(task.id)

      assert [
               %{"question" => "Which branch?"},
               %{
                 "question" => "Which branch, and may I force push?",
                 "replaces_open_question" => true
               }
             ] = question_reports(coordinator.id)
    end

    # A message sent before the question cannot be its answer.
    test "a message queued before the question waits until it has its answer",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)

      {:ok, early} = Tasks.send_to_task(coordinator, task.id, "Also update the changelog")
      {:ok, _} = Tasks.request_input(task, "Which branch?")
      assert Sessions.get_session(task.id).status == "waiting_input"
      assert Sessions.open_question(Sessions.get_session(task.id))
      assert %{state: "queued"} = input(task.id, early.seq)

      # The wait and its question are written together.
      types =
        for %{type: type} = event <- Sessions.list_events(task.id),
            type in ["input_requested", "status_changed"],
            do: if(type == "status_changed", do: event.payload["to"], else: type)

      assert ["waiting_input", "input_requested"] = Enum.take(types, -2)

      {:ok, %{state: "delivered"}} = answer(coordinator, task, "main")
      assert Sessions.get_session(task.id).status == "running"
      :ok = Sessions.signal(task.id, "turn_ended")
      assert %{state: "delivered"} = input(task.id, early.seq)
    end

    # Finding 2: a question that reached nobody, because Joseph's
    # conversation had ended, was never passed on when the task asked again.
    test "a repeat reaches a conversation that did not have the question",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      {:ok, _} = Sessions.cancel(coordinator.id)

      {:ok, _} = Tasks.request_input(task, "Which branch?")
      assert question_reports(coordinator.id) == []

      fresh = running_session(%{kind: "coordinator", name: "coordinator"})
      {:ok, _} = Tasks.request_input(task, "Which branch?")
      {:ok, _} = Tasks.request_input(task, "Which branch?")

      assert [%{"question" => "Which branch?"}] = questions(task.id)
      assert [%{"question" => "Which branch?"}] = question_reports(fresh.id)
    end

    # Finding 3: two calls at once both found no open question.
    test "the same question asked at once from several calls is reported once",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)

      1..8
      |> Enum.map(fn _ -> Task.async(fn -> Tasks.request_input(task, "Which branch?") end) end)
      |> Enum.each(&assert({:ok, _} = Task.await(&1)))

      assert [_] = questions(task.id)
      assert [_] = question_reports(coordinator.id)
    end

    # Round 2, finding 1: a question whose report reached nobody waited for
    # good, since the task is told not to ask again.
    test "a new conversation of Joseph's is told of every question still open",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      answered = start_running_task(coordinator)
      {:ok, _} = Tasks.request_input(answered, "Which tag?")
      {:ok, _} = answer(coordinator, answered, "v1")

      # A task's own child reports to it, not to Joseph.
      child = running_session(%{kind: "worker", name: "logs", parent_id: task.id})

      {:ok, _} = Tasks.request_input(child, "Which day?")

      {:ok, _} = Tasks.request_input(task, "Which branch?")
      {:ok, _} = Tasks.request_input(task, "Which branch, and may I force push?")
      {:ok, _} = Sessions.cancel(coordinator.id)

      {:ok, fresh} = Joseph.Coordinator.ensure_started()
      refute fresh.id == coordinator.id

      # Asked before the conversation began, so it replaces nothing there.
      assert [%{"question" => "Which branch, and may I force push?"} = report] =
               question_reports(fresh.id)

      refute Map.has_key?(report, "replaces_open_question")

      # The task asking again, as it should not, adds nothing.
      {:ok, _} = Tasks.request_input(task, "Which branch, and may I force push?")
      assert [_] = question_reports(fresh.id)
    end

    # Review of PR #172, finding 1: the question went to the new
    # conversation as stored, secrets and all.
    test "a question told to a new conversation is masked", %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      {:ok, _} = Tasks.request_input(task, "May I use this?\npassword: hunter2")
      {:ok, _} = Sessions.cancel(coordinator.id)

      {:ok, fresh} = Joseph.Coordinator.ensure_started()

      assert [%{"question" => "May I use this?\npassword: [redacted]"}] =
               question_reports(fresh.id)
    end

    # Second review of PR #241, N8: each string of the payload was masked
    # alone, so a value under a secret's name went whole.
    test "a question told to a new conversation is masked as data", %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      {:ok, _} = Tasks.request_input(task, "May I use this?")

      %{} = event = Sessions.open_question(Sessions.get_session(task.id))

      event
      |> Ecto.Changeset.change(
        payload: Map.put(event.payload, "details", %{"password" => "kq8zR2m1xx"})
      )
      |> Joseph.Repo.update!()

      # The conversation has read the question, so the next one is told it from
      # the task's log.
      :ok = Sessions.signal(coordinator.id, "turn_ended")
      {:ok, _} = Sessions.cancel(coordinator.id)
      {:ok, fresh} = Joseph.Coordinator.ensure_started()

      assert [%{"question" => "May I use this?", "details" => %{"password" => "[redacted]"}}] =
               question_reports(fresh.id)
    end

    # Reviews of PR #241, M1 and N1: the payload was masked, but the task's
    # name beside it went as stored, in this report and every other.
    test "a report names its task masked", %{coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "Fix it", name: "fix login password: swordfish"})

      {:ok, _} = Tasks.request_input(task, "May I?")
      {:ok, _} = Tasks.report_progress(task, "Half way", nil, important: true)
      {:ok, _} = Sessions.cancel(coordinator.id)
      {:ok, fresh} = Joseph.Coordinator.ensure_started()

      reports =
        for input <- Sessions.list_inputs(coordinator.id) ++ Sessions.list_inputs(fresh.id),
            %{"task" => %{"name" => _}} = report <- [Jason.decode!(input.body)],
            do: report

      assert Enum.any?(reports, &(&1["type"] == "input_requested"))
      assert length(reports) >= 3

      for report <- reports do
        assert report["task"] == %{"id" => task.id, "name" => "fix login password: [redacted]"}
      end
    end

    # Round 2, finding 3: two questions at once were recorded in one order
    # and could be reported in the other.
    test "a question and its report are one step, so reports keep the questions' order",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      joseph = GenServer.whereis(Joseph.Sessions.Server.via(coordinator.id))

      # Hold the first report on its way to Joseph.
      :ok = :sys.suspend(joseph)
      first = Task.async(fn -> Tasks.request_input(task, "First?") end)
      wait_for(fn -> questions(task.id) != [] end)

      second = Task.async(fn -> Tasks.request_input(task, "Second?") end)
      Process.sleep(100)

      # The second question waits until the first is reported.
      assert [%{"question" => "First?"}] = questions(task.id)

      :ok = :sys.resume(joseph)
      assert {:ok, _} = Task.await(first)
      assert {:ok, _} = Task.await(second)

      assert [%{"question" => "First?"}, %{"question" => "Second?"}] = questions(task.id)

      assert [
               %{"question" => "First?"},
               %{"question" => "Second?", "replaces_open_question" => true}
             ] = question_reports(coordinator.id)
    end

    # Round 2, finding 5: a key another sender chose stood in for a report.
    test "a report's key is the task's own, apart from other senders' keys",
         %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      {:ok, _} = Tasks.request_input(task, "Which branch?")
      [%{seq: seq}] = for %{type: "input_requested"} = e <- Sessions.list_events(task.id), do: e
      key = "input_requested:#{task.id}:#{seq}"
      report = last_input(coordinator.id)
      assert report.idempotency_key == key

      {:ok, mine} =
        Sessions.send_input(coordinator.id, %{body: "Hello", sender: "user", idempotency_key: key})

      refute mine.seq == report.seq
      assert mine.body == "Hello"

      # The same sender's repeat is still the input it sent first.
      {:ok, again} =
        Sessions.send_input(coordinator.id, %{body: "Hello", sender: "user", idempotency_key: key})

      assert again.seq == mine.seq
    end

    # Round 2, finding 6: a non-breaking space made the same question new.
    test "Unicode spacing alone does not make a question new", %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      {:ok, _} = Tasks.request_input(task, "Which branch?")
      {:ok, _} = Tasks.request_input(task, "Which branch?")
      {:ok, _} = Tasks.request_input(task, "Which branch?​")

      assert [_] = questions(task.id)
      assert [_] = question_reports(coordinator.id)
    end

    # Round 2, finding 4: a question with no sender crashed the session's
    # process when its event was written.
    test "Sessions.ask needs a sender", %{coordinator: coordinator} do
      task = start_running_task(coordinator)
      pid = GenServer.whereis(Joseph.Sessions.Server.via(task.id))

      assert {:error, :sender_required} = Sessions.ask(task.id, "Which branch?", %{})
      assert {:error, :sender_required} = Sessions.ask(task.id, "Which branch?", %{sender: nil})
      assert {:error, :invalid_question} = Sessions.ask(task.id, nil, %{sender: "server"})

      assert GenServer.whereis(Joseph.Sessions.Server.via(task.id)) == pid
      assert Sessions.get_session(task.id).status == "running"
      assert questions(task.id) == []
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
