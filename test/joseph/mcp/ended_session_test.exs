defmodule Joseph.MCP.EndedSessionTest do
  # A token outlives its session by a few minutes, and a connection keeps
  # the session it was opened for as it was then. A task or long-running
  # session that has ended keeps neither its tools nor its access through
  # them.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    %{coordinator: coordinator}
  end

  test "a worker's tools answer it while it works", %{coordinator: coordinator} do
    worker = running_session(%{parent_id: coordinator.id})

    assert {:ok, _} =
             Tools.call(worker, "report_progress", %{"message" => "halfway", "important" => true})
  end

  test "a completed worker's connection can no longer report or ask",
       %{coordinator: coordinator} do
    # What the connection holds: the session as it was when it connected.
    worker = running_session(%{parent_id: coordinator.id})
    {:ok, _} = Tasks.complete_task(worker, %{outcome: "done"})

    for {name, args} <- [
          {"report_progress", %{"message" => "more", "important" => true}},
          {"request_input", %{"question" => "anything?"}},
          {"fail_task", %{"reason" => "changed my mind"}}
        ] do
      assert {:error, "this task has ended (completed)" <> _} = Tools.call(worker, name, args)
    end

    refute Enum.any?(Sessions.list_events(worker.id), &(&1.type == "progress"))
    assert %Session{status: "completed"} = Sessions.get_session(worker.id)

    # A completion repeated, as after a reply lost on the way, writes
    # nothing and is answered.
    assert {:ok, _} = Tools.call(worker, "complete_task", %{"outcome" => "done"})
  end

  test "an archived worker's tools are refused", %{coordinator: coordinator} do
    worker = running_session(%{parent_id: coordinator.id})
    {:ok, _} = Tasks.fail_task(worker, "broken")
    assert {:ok, _} = Tools.call(worker, "fail_task", %{"reason" => "broken"})
    {:ok, _} = Tasks.archive_task(coordinator, worker.id)

    for name <- ~w(report_progress complete_task fail_task) do
      assert {:error, "this task has ended (archived)" <> _} =
               Tools.call(worker, name, %{"message" => "x", "outcome" => "x", "reason" => "x"})
    end
  end

  test "a long-running session that has ended cannot start tasks",
       %{coordinator: coordinator} do
    ops = running_session(%{kind: "long-running", parent_id: coordinator.id, name: "ops"})
    {:ok, _} = Sessions.cancel(ops.id)

    assert {:error, "this task has ended (cancelled)" <> _} =
             Tools.call(ops, "start_task", %{"brief" => "do something"})

    assert {:error, "this task has ended" <> _} = Tools.call(ops, "list_tasks", %{})
    assert Tasks.list_tasks() |> Enum.filter(&(&1.parent_id == ops.id)) == []
  end

  test "a completion repeated after the task was archived writes nothing",
       %{coordinator: coordinator} do
    worker = running_session(%{parent_id: coordinator.id})
    {:ok, _} = Tasks.complete_task(worker, %{outcome: "done"})
    {:ok, _} = Tasks.archive_task(coordinator, worker.id)
    before = Sessions.list_events(worker.id)

    # The tools let the repeat through while they read the task as
    # completed, and the archive came between.
    assert {:error, {:closed, "archived"}} =
             Tasks.complete_task(worker, %{outcome: "done", pr_url: "https://example.com/pr/1"})

    assert {:error, {:closed, "archived"}} =
             Sessions.set_pr_url(worker.id, "https://example.com/pr/2")

    assert Sessions.list_events(worker.id) == before
    assert %Session{status: "archived", pr_url: nil} = Sessions.get_session(worker.id)
  end

  test "a closed task is not told its pull request was recorded, even the same one",
       %{coordinator: coordinator} do
    worker = running_session(%{parent_id: coordinator.id})
    url = "https://example.com/pr/1"
    {:ok, _} = Tasks.complete_task(worker, %{outcome: "done", pr_url: url})
    assert %Session{pr_url: ^url} = Sessions.get_session(worker.id)

    assert {:error, {:closed, "completed"}} = Sessions.set_pr_url(worker.id, url)
    {:ok, _} = Tasks.archive_task(coordinator, worker.id)
    assert {:error, {:closed, "archived"}} = Sessions.set_pr_url(worker.id, url)
  end

  describe "the hooks of a task that has ended" do
    defp started(coordinator) do
      worker = create_session(%{parent_id: coordinator.id, harness: "claude-code"})
      {:ok, _} = Sessions.start(worker.id)
      :ok = Sessions.signal(worker.id, "ready", %{"native_session_id" => "its-own"})
      :ok = Sessions.signal(worker.id, "turn_started", %{})
      worker
    end

    defp types(session), do: session.id |> Sessions.list_events() |> Enum.map(& &1.type)

    test "record what a one-turn task ran with, and nothing else", %{coordinator: coordinator} do
      worker = started(coordinator)
      {:ok, _} = Tasks.complete_task(worker, %{outcome: "done"})
      before = types(worker)

      :ok = Sessions.signal(worker.id, "notification", %{"message" => "waiting for you"})
      :ok = Sessions.signal(worker.id, "turn_started", %{"native_session_id" => "another"})
      assert types(worker) == before

      assert %Session{native_session_id: "its-own", status: "completed"} =
               Sessions.get_session(worker.id)

      # The hook that ends the turn it completed in says what it ran with.
      :ok = Sessions.signal(worker.id, "turn_ended", %{"model" => "claude-opus-5-5"})
      assert %Session{model_in_use: "claude-opus-5-5"} = Sessions.get_session(worker.id)
      recorded = types(worker)

      # Once: any later hook changes nothing.
      :ok = Sessions.signal(worker.id, "turn_ended", %{"model" => "claude-haiku-5-5"})
      :ok = Sessions.signal(worker.id, "turn_failed", %{"effort" => "max"})
      assert types(worker) == recorded

      assert %Session{model_in_use: "claude-opus-5-5", effort_in_use: nil} =
               Sessions.get_session(worker.id)
    end

    test "of a task closed between turns change nothing", %{coordinator: coordinator} do
      worker = started(coordinator)
      :ok = Sessions.signal(worker.id, "turn_ended", %{})
      {:ok, _} = Sessions.cancel(worker.id)
      before = types(worker)

      :ok = Sessions.signal(worker.id, "turn_ended", %{"model" => "claude-opus-5-5"})
      assert types(worker) == before
      assert %Session{model_in_use: nil, status: "cancelled"} = Sessions.get_session(worker.id)
    end

    test "of an archived task change nothing", %{coordinator: coordinator} do
      worker = started(coordinator)
      {:ok, _} = Tasks.complete_task(worker, %{outcome: "done"})
      {:ok, _} = Tasks.archive_task(coordinator, worker.id)
      before = types(worker)

      :ok = Sessions.signal(worker.id, "notification", %{"message" => "waiting for you"})
      :ok = Sessions.signal(worker.id, "turn_started", %{"native_session_id" => "another"})
      :ok = Sessions.signal(worker.id, "turn_ended", %{"model" => "claude-opus-5-5"})

      assert types(worker) == before

      assert %Session{native_session_id: "its-own", model_in_use: nil, status: "archived"} =
               Sessions.get_session(worker.id)
    end
  end
end
