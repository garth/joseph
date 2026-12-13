defmodule JosephWeb.DashboardGroupingTest do
  use JosephWeb.ConnCase

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.{Repo, Sessions}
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

      :archived ->
        {:ok, _} = Sessions.cancel(session.id)
        {:ok, _} = Sessions.archive(session.id)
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

  test "the list is always grouped, in order, with Archived closed", %{conn: conn} do
    t = mixed()
    ar = task("ar", :archived, 5)
    q = task("q", :queued, 25)
    {:ok, view, _html} = live(conn, ~p"/")

    assert listed(view) == [
             "tasks-group-active",
             t.a2.id,
             t.a1.id,
             "tasks-group-paused",
             t.p1.id,
             "tasks-group-queued",
             q.id,
             "tasks-group-finished",
             t.f2.id,
             t.f1.id,
             "tasks-group-archived"
           ]

    refute has_element?(view, "#task-#{ar.id}")
    refute has_element?(view, "#toggle-order")
    refute has_element?(view, "#toggle-archived")

    for {group, expanded} <- [
          active: true,
          paused: true,
          queued: true,
          finished: true,
          archived: false
        ] do
      assert has_element?(
               view,
               "#tasks-group-#{group}-toggle[aria-expanded=#{expanded}][aria-controls=tasks]"
             )
    end

    assert has_element?(view, "#tasks-group-active-count", "2")
    assert has_element?(view, "#tasks-group-archived-count", "1")
  end

  test "only Active and Paused are coloured", %{conn: conn} do
    mixed()
    task("ar", :archived, 5)
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "h3#tasks-group-paused.text-\\[color\\:var\\(--glass-warning\\)\\]")
    assert has_element?(view, "h3#tasks-group-active.text-\\[color\\:var\\(--glass-info\\)\\]")
    refute has_element?(view, "h3#tasks-group-finished[class*=glass-info]")
    refute has_element?(view, "h3#tasks-group-finished[class*=glass-warning]")
    refute has_element?(view, "h3#tasks-group-archived[class*=glass-info]")
    refute has_element?(view, "h3#tasks-group-archived[class*=glass-warning]")
  end

  test "clicking a header closes a group and opens it again, in the address", %{conn: conn} do
    t = mixed()
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#tasks-group-paused-toggle") |> render_click()
    assert_patch(view, ~p"/?collapsed=paused")
    assert has_element?(view, "#tasks-group-paused-toggle[aria-expanded=false]")
    assert has_element?(view, "#tasks-group-paused-count", "1")
    refute has_element?(view, "#task-#{t.p1.id}")

    assert listed(view) == [
             "tasks-group-active",
             t.a2.id,
             t.a1.id,
             "tasks-group-paused",
             "tasks-group-finished",
             t.f2.id,
             t.f1.id
           ]

    view |> element("#tasks-group-finished-toggle") |> render_click()
    assert_patch(view, ~p"/?collapsed=paused+finished")

    view |> element("#tasks-group-paused-toggle") |> render_click()
    view |> element("#tasks-group-finished-toggle") |> render_click()
    assert_patch(view, ~p"/")
    assert has_element?(view, "#task-#{t.p1.id}")
  end

  test "Archived opens with expanded=archived and the address is all the state", %{conn: conn} do
    t = mixed()
    ar = task("ar", :archived, 5)
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#tasks-group-archived-toggle") |> render_click()
    assert_patch(view, ~p"/?expanded=archived")
    assert has_element?(view, "#task-#{ar.id}")
    assert has_element?(view, "#tasks-group-archived-toggle[aria-expanded=true]")

    # Nothing is saved: a bare address is the default again, a shared or
    # reloaded one has its own state, and back and forward follow it.
    {:ok, bare, _html} = live(conn, ~p"/")
    refute has_element?(bare, "#task-#{ar.id}")

    {:ok, shared, _html} = live(conn, ~p"/?collapsed=active&expanded=archived")
    assert has_element?(shared, "#task-#{ar.id}")
    refute has_element?(shared, "#task-#{t.a1.id}")
    assert has_element?(shared, "#tasks-group-active-toggle[aria-expanded=false]")

    render_patch(shared, ~p"/")
    assert has_element?(shared, "#task-#{t.a1.id}")
    refute has_element?(shared, "#task-#{ar.id}")

    # A name that is no group is ignored.
    {:ok, odd, _html} = live(conn, ~p"/?collapsed=nonsense+paused")
    refute has_element?(odd, "#task-#{t.p1.id}")
    assert has_element?(odd, "#task-#{t.a1.id}")
  end

  test "a closed group's tasks are not loaded, and its header takes its place", %{conn: conn} do
    # Twenty-five active tasks fill the first page and run onto the second.
    for n <- 1..25, do: task("busy #{n}", :active, 5 + n)
    waiting = task("needs you", :paused, 60)
    done = task("done", :finished, 70)

    {:ok, view, _html} = live(conn, ~p"/?collapsed=paused")
    assert has_element?(view, "#tasks-range", "1 to 20 of 26")
    refute has_element?(view, "#tasks-group-paused")

    view |> element("a#tasks-next") |> render_click()
    assert has_element?(view, "#tasks-range", "21 to 26 of 26")
    # The closed header comes after the last Active task, before Finished.
    assert Enum.take(listed(view), -3) == ["tasks-group-paused", "tasks-group-finished", done.id]
    refute has_element?(view, "#task-#{waiting.id}")

    # With everything closed, the headers are all there is.
    {:ok, closed, _html} = live(conn, ~p"/?collapsed=active+paused+finished")

    assert listed(closed) ==
             [
               "tasks-group-active",
               "tasks-group-paused",
               "tasks-group-finished",
               "tasks-group-archived"
             ]
             |> Enum.take(3)

    refute has_element?(closed, "#tasks-pager")
  end

  test "groups run across the pages, and the pager says which way a paused task is",
       %{conn: conn} do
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
    assert has_element?(view, ~s|a#tasks-previous[data-tone="running"]|)
  end

  test "a task that changes group moves to it", %{conn: conn} do
    t = mixed()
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

  test "Sessions orders, counts and pages by group in step" do
    t = mixed()
    q = task("q", :queued, 25)
    ar = task("ar", :archived, 5)
    opts = [order: :grouped, include_archived: true]

    ids = Enum.map(Sessions.list_sessions(opts), & &1.id)
    assert ids == [t.a2.id, t.a1.id, t.p1.id, q.id, t.f2.id, t.f1.id, ar.id]

    assert Enum.map(Sessions.list_sessions(opts), &Sessions.group/1) ==
             [:active, :active, :paused, :queued, :finished, :finished, :archived]

    assert Sessions.group_counts(include_archived: true) ==
             %{active: 2, paused: 1, queued: 1, finished: 2, archived: 1}

    assert Sessions.count_sessions(opts ++ [newer_than: Sessions.get_session(t.f2.id)]) == 4
    assert Sessions.count_sessions(opts ++ [newer_than: Sessions.get_session(ar.id)]) == 6

    assert Sessions.list_sessions(opts ++ [limit: 2, offset: 5]) |> Enum.map(& &1.id) ==
             [t.f1.id, ar.id]

    assert Sessions.list_sessions(opts ++ [groups: [:paused, :archived]]) |> Enum.map(& &1.id) ==
             [t.p1.id, ar.id]
  end

  test "a closed group's tasks do not colour the pager", %{conn: conn} do
    for n <- 1..20, do: task("done #{n}", :finished, 100 + n)
    for n <- 1..21, do: task("busy #{n}", :active, n)

    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, ~s|a#tasks-next[data-tone="running"]|)

    {:ok, closed, _html} = live(conn, ~p"/?collapsed=active")
    refute has_element?(closed, "#tasks-pager a[data-tone]")
  end
end
