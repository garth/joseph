defmodule Joseph.MCP.ShortResultsTest do
  @moduledoc """
  The tools Joseph calls most give back only what it acts on, since
  every result stays in its context for the rest of the conversation.
  """
  use Joseph.DataCase

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Workspaces.Workspace

  import Joseph.SessionHelpers, only: [running_session: 1, stop_sessions_on_exit: 0]

  setup do
    Fake.observe()
    stop_sessions_on_exit()
    Application.put_env(:joseph, :repos, %{"app" => "/nowhere/app"})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(Joseph.Paths.get(:config))
    end)

    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{joseph: Sessions.get_session(session.id)}
  end

  # A running task in a worktree of app, made without git.
  defp task_in_app(joseph) do
    workspace =
      Repo.insert!(%Workspace{
        type: "repo",
        repo: "app",
        branch: "fix-login",
        lane: "branch",
        path: "/nowhere/worktree"
      })

    running_session(%{workspace_id: workspace.id, parent_id: joseph.id, name: "Fix login"})
  end

  describe "notify_user" do
    test "gives back the seq and the topics, not the message", %{joseph: joseph} do
      message = String.duplicate("A long answer. ", 100)

      assert {:ok, result} =
               Tools.call(joseph, "notify_user", %{
                 "message" => message,
                 "topics" => ["Joseph web app"]
               })

      assert Map.keys(result) |> Enum.sort() == [:seq, :topics]
      assert result.topics == ["Joseph web app"]
      refute Jason.encode!(result) =~ "A long answer"

      # The message itself is kept whole, under that number.
      event = Enum.find(Sessions.list_events(joseph.id), &(&1.seq == result.seq))
      assert event.type == "user_notified"
      assert event.payload["message"] == message
    end
  end

  describe "a task given back" do
    test "cancel_task gives a short summary with the workspace", %{joseph: joseph} do
      task = task_in_app(joseph)

      assert {:ok, %{task: summary}} = Tools.call(joseph, "cancel_task", %{"task_id" => task.id})

      assert summary == %{
               id: task.id,
               name: "Fix login",
               status: "cancelled",
               workspace: %{type: "repo", repo: "app", branch: "fix-login", lane: "branch"}
             }
    end

    test "archive_task gives a short summary", %{joseph: joseph} do
      task = task_in_app(joseph)
      {:ok, _} = Tasks.complete_task(task, %{outcome: "Done.", pr_url: nil})

      assert {:ok, %{task: summary}} = Tools.call(joseph, "archive_task", %{"task_id" => task.id})
      assert summary.id == task.id
      assert summary.status == "archived"
      refute Map.has_key?(summary, :harness)
      refute Map.has_key?(summary, :created_at)
      refute Map.has_key?(summary.workspace, :path)
    end

    test "start_task gives the decision and a short summary", %{joseph: joseph} do
      assert {:ok, result} =
               Tools.call(joseph, "start_task", %{"brief" => "Check the weather", "name" => "w"})

      assert result.decision in ["started", "queued"]
      assert result.rule
      assert %{id: _, name: "w", status: _, workspace: %{type: _}} = result.task
      refute Map.has_key?(result.task, :model)
      refute Map.has_key?(result.task, :last_activity_at)
    end
  end

  describe "list_tasks" do
    test "gives a short line for each task, and the whole record with full", %{joseph: joseph} do
      task = task_in_app(joseph)

      assert {:ok, %{tasks: tasks}} = Tools.call(joseph, "list_tasks", %{})
      listed = Enum.find(tasks, &(&1.id == task.id))

      assert Map.keys(listed) |> Enum.sort() ==
               [:attention, :id, :last_activity_at, :name, :pr_url, :status]

      assert {:ok, %{tasks: tasks}} = Tools.call(joseph, "list_tasks", %{"full" => true})
      full = Enum.find(tasks, &(&1.id == task.id))
      assert full.model == "default"
      assert full.workspace.path == "/nowhere/worktree"
      assert Map.has_key?(full, :duration_seconds)
    end
  end

  # Review of PR #172, finding 17: get_task loaded every input of a task,
  # bodies and all, to give the state of each.
  describe "get_task" do
    test "gives the newest hundred inputs without their bodies, and counts the rest",
         %{joseph: joseph} do
      task = running_session(%{parent_id: joseph.id, name: "Long task"})

      for seq <- 1..105 do
        Repo.insert!(%Joseph.Sessions.Input{
          session_id: task.id,
          seq: seq,
          sender: "session/" <> joseph.id,
          idempotency_key: "key-#{seq}",
          body: "brief #{seq} pwd: swordfish",
          state: "delivered"
        })
      end

      assert {:ok, %{inputs: inputs, earlier_inputs: 5}} =
               Tools.call(joseph, "get_task", %{"task_id" => task.id, "events" => 0})

      assert length(inputs) == 100
      assert %{seq: 6, state: "delivered", idempotency_key: "key-6"} = hd(inputs)
      assert List.last(inputs).seq == 105
      refute Enum.any?(inputs, &Map.has_key?(&1, :body))
      refute inspect(inputs) =~ "swordfish"

      assert {:ok, few} =
               Tools.call(joseph, "get_task", %{
                 "task_id" => running_session(%{parent_id: joseph.id}).id
               })

      refute Map.has_key?(few, :earlier_inputs)
    end
  end

  describe "a report from a task" do
    test "is one line and leaves out the empty fields", %{joseph: joseph} do
      task = task_in_app(joseph)

      {:ok, _} =
        Tasks.complete_task(task, %{
          outcome: "Done.",
          changes: [],
          needs_attention: ["Look at the login page."],
          pr_url: nil
        })

      body =
        joseph.id
        |> Sessions.list_inputs()
        |> Enum.map(& &1.body)
        |> Enum.find(&(&1 =~ "task_completed"))

      refute body =~ "\n"
      report = Jason.decode!(body)
      assert report["task"] == %{"id" => task.id, "name" => "Fix login"}
      assert report["payload"]["outcome"] == "Done."
      assert report["payload"]["needs_attention"] == ["Look at the login page."]
      refute Map.has_key?(report["payload"], "changes")
      refute Map.has_key?(report["payload"], "pr_url")
    end
  end
end
