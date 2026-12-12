defmodule Joseph.MCP.EndedSessionTest do
  # A token never expires, and a connection keeps the session it was
  # opened for as it was then. A task or long-running session that has
  # ended keeps neither its tools nor its access through them.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Tools
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()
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
end
