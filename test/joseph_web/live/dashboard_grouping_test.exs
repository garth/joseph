defmodule JosephWeb.DashboardGroupingTest do
  use JosephWeb.ConnCase

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.{Preferences, Repo, Sessions}
  alias Joseph.Sessions.Session

  setup do
    stop_sessions_on_exit()
    :ok
  end

  # A task in the group asked for, created `minutes` minutes ago.
  defp task(name, group, minutes) do
    session = create_session(%{name: name})

    case group do
      :active ->
        {:ok, _} = Sessions.set_status(session.id, "starting")
        {:ok, _} = Sessions.set_status(session.id, "running")

      :queued ->
        :ok

      :paused ->
        {:ok, _} = Sessions.set_status(session.id, "starting")
        {:ok, _} = Sessions.set_status(session.id, "running")
        Repo.update_all(where(Session, id: ^session.id), set: [attention: "stalled"])

      :finished ->
        {:ok, _} = Sessions.set_status(session.id, "starting")
        {:ok, _} = Sessions.set_status(session.id, "running")
        {:ok, _} = Sessions.set_status(session.id, "completed")
    end

    at = DateTime.add(DateTime.utc_now(), -minutes * 60, :second)
    Repo.update_all(where(Session, id: ^session.id), set: [created_at: at])
    session
  end

  # Ids of the tasks and headings in `#tasks`, in order.
  defp listed(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#tasks > [id^=task-], #tasks > h3")
    |> LazyHTML.attribute("id")
    |> Enum.map(&String.replace_prefix(&1, "task-", ""))
  end

  defp mixed do
    # Newest first by time: f2, a2, p1, a1, f1.
    f1 = task("f1", :finished, 50)
    a1 = task("a1", :active, 40)
    p1 = task("p1", :paused, 30)
    a2 = task("a2", :active, 20)
    f2 = task("f2", :finished, 10)
    %{f1: f1, a1: a1, p1: p1, a2: a2, f2: f2}
  end

  test "the list is ordered by time until the user chooses groups", %{conn: conn} do
    t = mixed()
    {:ok, view, _html} = live(conn, ~p"/")

    assert listed(view) == [t.f2.id, t.a2.id, t.p1.id, t.a1.id, t.f1.id]
    refute has_element?(view, "#tasks h3")
    assert has_element?(view, ~s|#toggle-order[aria-pressed="false"]|)
    assert has_element?(view, "#toggle-order .app-venn")
  end

  test "grouping by status gives active, paused and finished, each newest first",
       %{conn: conn} do
    t = mixed()
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#toggle-order") |> render_click()

    assert listed(view) == [
             "tasks-group-active",
             t.a2.id,
             t.a1.id,
             "tasks-group-paused",
             t.p1.id,
             "tasks-group-finished",
             t.f2.id,
             t.f1.id
           ]

    assert has_element?(view, ~s|#toggle-order[aria-pressed="true"]|)
    assert has_element?(view, "h3#tasks-group-paused", "Paused")
    assert has_element?(view, "h3#tasks-group-paused.text-\\[color\\:var\\(--glass-warning\\)\\]")
    assert has_element?(view, "h3#tasks-group-active.text-\\[color\\:var\\(--glass-info\\)\\]")
    refute has_element?(view, "h3#tasks-group-finished[class*=glass-info]")
    assert Preferences.task_order() == :status

    # The choice is the user's, so a fresh page and another device have it.
    {:ok, other, _html} = live(conn, ~p"/")
    assert has_element?(other, "#tasks-group-finished")

    other |> element("#toggle-order") |> render_click()
    assert Preferences.task_order() == :time
    refute has_element?(other, "#tasks h3")
  end

  test "a task that changes group moves to it", %{conn: conn} do
    t = mixed()
    Preferences.put_task_order(:status)
    {:ok, view, _html} = live(conn, ~p"/")

    {:ok, _} = Sessions.set_status(t.a1.id, "completed")

    assert listed(view) == [
             "tasks-group-active",
             t.a2.id,
             "tasks-group-paused",
             t.p1.id,
             "tasks-group-finished",
             t.f2.id,
             t.a1.id,
             t.f1.id
           ]
  end

  test "groups run across the pages, and the pager says which way a paused task is",
       %{conn: conn} do
    Preferences.put_task_order(:status)
    # Twenty-one active tasks are newer than the one that waits.
    for n <- 1..21, do: task("busy #{n}", :active, 5 + n)
    waiting = task("needs you", :paused, 60)

    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#task-#{waiting.id}")
    assert has_element?(view, "h3#tasks-group-active")
    refute has_element?(view, "#tasks-group-paused")
    assert has_element?(view, ~s|a#tasks-next[data-tone="paused"]|)

    view |> element("a#tasks-next") |> render_click()
    assert_patch(view, ~p"/?page=2")
    assert has_element?(view, "h3#tasks-group-paused")
    assert has_element?(view, "#task-#{waiting.id}")
    # Page 1 holds only running tasks.
    assert has_element?(view, ~s|a#tasks-previous[data-tone="running"]|)
  end

  test "queued tasks have a group of their own, between active and paused", %{conn: conn} do
    t = mixed()
    q = task("q", :queued, 25)
    Preferences.put_task_order(:status)
    {:ok, view, _html} = live(conn, ~p"/")

    assert listed(view) == [
             "tasks-group-active",
             t.a2.id,
             t.a1.id,
             "tasks-group-queued",
             q.id,
             "tasks-group-paused",
             t.p1.id,
             "tasks-group-finished",
             t.f2.id,
             t.f1.id
           ]

    assert has_element?(view, "h3#tasks-group-queued", "Queued")
  end

  test "Sessions orders and ranks by group" do
    t = mixed()

    assert Sessions.list_sessions(order: :grouped) |> Enum.map(& &1.id) ==
             [t.a2.id, t.a1.id, t.p1.id, t.f2.id, t.f1.id]

    assert Enum.map(Sessions.list_sessions(order: :grouped), &Sessions.group/1) ==
             [:active, :active, :paused, :finished, :finished]

    assert Sessions.count_sessions(order: :grouped, newer_than: Sessions.get_session(t.f2.id)) ==
             3

    q = task("q", :queued, 25)

    assert Sessions.list_sessions(order: :grouped) |> Enum.map(& &1.id) ==
             [t.a2.id, t.a1.id, q.id, t.p1.id, t.f2.id, t.f1.id]

    assert Enum.map(Sessions.list_sessions(order: :grouped), &Sessions.group/1) ==
             [:active, :active, :queued, :paused, :finished, :finished]
  end

  test "the address carries the grouping and a clean one follows the saved choice", %{conn: conn} do
    mixed()
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#tasks h3")

    view |> element("#toggle-order") |> render_click()
    assert_patch(view, ~p"/?grouped=1")
    assert has_element?(view, "#tasks-group-finished")

    # A reloaded or shared link keeps the grouping, whatever is saved.
    Preferences.put_task_order(:time)
    {:ok, shared, _html} = live(conn, ~p"/?grouped=1")
    assert has_element?(shared, ~s|#toggle-order[aria-pressed="true"]|)
    assert has_element?(shared, "#tasks-group-finished")

    # Without it the saved choice stands, and `grouped=0` overrides it.
    Preferences.put_task_order(:status)
    {:ok, bare, _html} = live(conn, ~p"/")
    assert has_element?(bare, "#tasks-group-finished")
    {:ok, flat, _html} = live(conn, ~p"/?grouped=0")
    refute has_element?(flat, "#tasks h3")

    flat |> element("#toggle-order") |> render_click()
    assert_patch(flat, ~p"/?grouped=1")
  end

  test "the grouping stays through the archive filter and a change of the address", %{conn: conn} do
    mixed()
    {:ok, view, _html} = live(conn, ~p"/?grouped=1")

    assert view |> element("#toggle-archived") |> render() =~ "grouped=1"
    view |> element("#toggle-archived") |> render_click()
    assert_patch(view, ~p"/?archived=1&grouped=1")
    assert has_element?(view, "#tasks-group-finished")

    # Back to a link with no grouping, and the list follows the address.
    render_patch(view, ~p"/?grouped=0")
    refute has_element?(view, "#tasks h3")
    render_patch(view, ~p"/?grouped=1")
    assert has_element?(view, "#tasks-group-finished")
  end
end
