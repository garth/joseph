defmodule JosephWeb.DashboardTasksDotTest do
  # The dot on the phone's tasks button: where the tasks stand, all
  # together, with the button's name saying the same in words.
  use JosephWeb.ConnCase

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  defp coordinator do
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    session
  end

  defp start(session, name) do
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: name})
    task
  end

  defp label(state), do: "#tasks-open[aria-label='#{state}']"

  test "no tasks, no dot", %{conn: conn} do
    coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    refute has_element?(view, "#tasks-state")
    refute has_element?(view, "#tasks-attention")
    assert has_element?(view, label("Tasks"))
  end

  test "a running task shows the running dot, live", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#tasks-state")

    start(session, "one")
    assert has_element?(view, "#tasks-open #tasks-state[data-state=running][aria-hidden]")
    assert has_element?(view, label("Tasks, 1 running"))

    start(session, "two")
    assert has_element?(view, label("Tasks, 2 running"))
  end

  test "a task that needs the user makes it pending, shown by the count", %{conn: conn} do
    session = coordinator()
    task = start(session, "one")
    start(session, "two")
    {:ok, view, _html} = live(conn, ~p"/")

    {:ok, _} = Tasks.request_input(task, "Which branch?")

    # The count is in the pending colour already, so it stands in for the
    # dot.
    assert has_element?(view, "#tasks-open #tasks-attention", "1")
    refute has_element?(view, "#tasks-state")
    assert has_element?(view, label("Tasks, 1 needs you, 1 running"))
  end

  test "a queued task makes it pending, with the dot", %{conn: conn} do
    session = coordinator()
    task = start(session, "one")
    Repo.update_all(from(s in Session, where: s.id == ^task.id), set: [status: "queued"])

    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#tasks-state[data-state=pending]")
    refute has_element?(view, "#tasks-attention")
    assert has_element?(view, label("Tasks, 1 waiting to start"))
  end

  test "all done is green, and failed or cancelled tasks count as done", %{conn: conn} do
    session = coordinator()
    done = start(session, "one")
    failed = start(session, "two")
    cancelled = start(session, "three")
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#tasks-state[data-state=running]")

    {:ok, _} = Tasks.complete_task(Sessions.get_session(done.id), %{outcome: "done"})
    {:ok, _} = Tasks.fail_task(Sessions.get_session(failed.id), "no luck")
    assert has_element?(view, label("Tasks, 1 running"))

    {:ok, _} = Tasks.cancel_task(session, cancelled.id)
    assert has_element?(view, "#tasks-state[data-state=done]")
    assert has_element?(view, label("Tasks, all done"))
  end

  test "an idle task with nothing outstanding counts as done", %{conn: conn} do
    session = coordinator()
    task = start(session, "one")
    :ok = Sessions.signal(task.id, "turn_ended", %{})
    {:ok, view, _html} = live(conn, ~p"/")

    assert %{status: "idle", attention: nil} = Sessions.get_session(task.id)
    assert has_element?(view, "#tasks-state[data-state=done]")
  end

  test "archived tasks are left out", %{conn: conn} do
    session = coordinator()
    task = start(session, "one")
    {:ok, _} = Tasks.complete_task(Sessions.get_session(task.id), %{outcome: "done"})
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#tasks-state[data-state=done]")

    {:ok, _} = Sessions.archive(task.id)
    refute has_element?(view, "#tasks-state")
    assert has_element?(view, label("Tasks"))
  end
end
