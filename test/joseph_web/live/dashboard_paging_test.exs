defmodule JosephWeb.DashboardPagingTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()
    :ok
  end

  # Makes `count` tasks and returns them newest first, as the page lists them.
  defp tasks(count) do
    for number <- 1..count, do: create_session(%{name: "task-#{number}"})
    Tasks.list_tasks(order: :newest)
  end

  defp shown(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#tasks > [id^=task-]")
    |> LazyHTML.attribute("id")
    |> Enum.map(&String.replace_prefix(&1, "task-", ""))
  end

  defp ids(tasks), do: Enum.map(tasks, & &1.id)

  # Queued tasks are yellow in the pager (as on the phone's tasks button),
  # so a test about one task's colour cancels the others first.

  test "a short list has one page and no way to turn it", %{conn: conn} do
    tasks = tasks(3)
    {:ok, view, _html} = live(conn, ~p"/")

    assert shown(view) == ids(tasks)
    assert has_element?(view, "#tasks-range", "1 to 3 of 3")
    assert has_element?(view, "span#tasks-previous[aria-disabled]")
    assert has_element?(view, "span#tasks-next[aria-disabled]")
  end

  test "no tasks, no pager", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#tasks-empty")
    refute has_element?(view, "#tasks-pager")
  end

  test "twenty tasks to a page, newest first, with the page in the address", %{conn: conn} do
    tasks = tasks(45)
    {:ok, view, _html} = live(conn, ~p"/")

    assert shown(view) == tasks |> Enum.take(20) |> ids()
    assert has_element?(view, "#tasks-range", "1 to 20 of 45")
    assert has_element?(view, "#tasks-range", "Page 1 of 3")
    assert has_element?(view, "#task-count", "45")
    assert has_element?(view, "span#tasks-previous[aria-disabled]")

    view |> element("a#tasks-next") |> render_click()
    assert_patch(view, ~p"/?page=2")
    assert shown(view) == tasks |> Enum.slice(20, 20) |> ids()
    assert has_element?(view, "#tasks-range", "21 to 40 of 45")
    # A page that was turned to starts at its top.
    assert_push_event(view, "tasks:page", %{})

    view |> element("a#tasks-next") |> render_click()
    assert_patch(view, ~p"/?page=3")
    assert shown(view) == tasks |> Enum.drop(40) |> ids()
    assert has_element?(view, "#tasks-range", "41 to 45 of 45")
    assert has_element?(view, "span#tasks-next[aria-disabled]")

    view |> element("a#tasks-previous") |> render_click()
    assert_patch(view, ~p"/?page=2")
    assert has_element?(view, "#tasks-range", "21 to 40 of 45")
  end

  test "a reload comes back to the page in the address", %{conn: conn} do
    tasks = tasks(25)

    {:ok, view, _html} = live(conn, ~p"/?page=2")
    assert shown(view) == tasks |> Enum.drop(20) |> ids()
    assert has_element?(view, "#tasks-range", "21 to 25 of 25")
    assert has_element?(view, ~s(a#tasks-previous[href="/"]))

    # A page past the end, or one that is no number, shows a page there is.
    {:ok, view, _html} = live(conn, ~p"/?page=9")
    assert has_element?(view, "#tasks-range", "21 to 25 of 25")

    {:ok, view, _html} = live(conn, ~p"/?page=first")
    assert has_element?(view, "#tasks-range", "1 to 20 of 25")
  end

  test "the database is asked for one page, not for every task", %{conn: _conn} do
    tasks(25)

    assert length(Tasks.list_tasks(order: :newest, limit: 20)) == 20
    assert length(Tasks.list_tasks(order: :newest, limit: 20, offset: 20)) == 5
    assert Tasks.count_tasks() == 25
  end

  test "a new task joins the first page at once and pushes the oldest off it", %{conn: conn} do
    tasks = tasks(20)
    {:ok, view, _html} = live(conn, ~p"/")
    assert shown(view) == ids(tasks)

    new = create_session(%{name: "newest"})

    assert shown(view) == [new.id | tasks |> Enum.take(19) |> ids()]
    assert has_element?(view, "#tasks-range", "1 to 20 of 21")
    assert has_element?(view, "a#tasks-next")
    refute has_element?(view, "#tasks-new")
  end

  test "a new task leaves a later page as the reader has it", %{conn: conn} do
    tasks = tasks(30)
    {:ok, view, _html} = live(conn, ~p"/?page=2")
    page = tasks |> Enum.drop(20) |> ids()
    assert shown(view) == page

    create_session(%{name: "newest"})

    assert shown(view) == page
    assert has_element?(view, "#task-count", "31")
    assert has_element?(view, ~s(a#tasks-new[href="/"]), "1 new task")

    create_session(%{name: "newer still"})
    assert has_element?(view, "#tasks-new", "2 new tasks")

    # Going to them reads the first page afresh.
    view |> element("#tasks-new") |> render_click()
    assert_patch(view, ~p"/")
    assert has_element?(view, "#tasks", "newer still")
    refute has_element?(view, "#tasks-new")
  end

  defp running(name) do
    session = create_session(%{name: name})
    {:ok, _} = Sessions.set_status(session.id, "starting")
    {:ok, _} = Sessions.set_status(session.id, "running")
    session
  end

  defp waiting(name) do
    session = running(name)
    {:ok, _} = Tasks.request_input(Sessions.get_session(session.id), "Which?")
    session
  end

  defp finished(name) do
    session = create_session(%{name: name})
    {:ok, _} = Sessions.cancel(session.id)
    session
  end

  test "a task that changes group leaves a page that is not its own as it was", %{conn: conn} do
    for n <- 1..20, do: running("busy #{n}")
    for n <- 1..5, do: create_session(%{name: "waits #{n}"})
    tasks = Tasks.list_tasks(order: :newest)
    {:ok, view, _html} = live(conn, ~p"/?page=2")
    page = tasks |> Enum.drop(20) |> ids()
    elsewhere = Enum.at(tasks, 3)

    # It leaves the Queued group for Active, but stays on page 1, the
    # newest of the Active ones; page 2 still holds the same tasks.
    {:ok, _} = Sessions.set_status(elsewhere.id, "starting")

    assert shown(view) == page
    refute has_element?(view, "#task-#{elsewhere.id}")
  end

  test "a task that runs on another page colours Next blue, and Previous too", %{conn: conn} do
    for n <- 1..21, do: running("busy #{n}")

    {:ok, view, _html} = live(conn, ~p"/")
    # The 21st is on page 2: Next is blue, with a dot and words.
    assert has_element?(view, ~s|a#tasks-next[data-tone="running"][aria-label*="running"]|)
    assert has_element?(view, "a#tasks-next .pager-dot")
    refute has_element?(view, "#tasks-waiting")

    view |> element("a#tasks-next") |> render_click()
    assert_patch(view, ~p"/?page=2")
    refute has_element?(view, ~s|a#tasks-next[data-tone]|)
    assert has_element?(view, ~s|a#tasks-previous[data-tone="running"]|)
  end

  test "a task that waits on another page turns Next yellow, and yellow beats blue",
       %{conn: conn} do
    for n <- 1..20, do: running("busy #{n}")
    old = running("old")
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, ~s|a#tasks-next[data-tone="running"]|)

    # It asks a question: it moves to Paused, after every Active task, and
    # Next turns yellow. The first page keeps its tasks.
    {:ok, _} = Tasks.request_input(Sessions.get_session(old.id), "Which branch?")
    assert has_element?(view, "#tasks-attention", "1")
    assert has_element?(view, ~s|a#tasks-next[data-tone="paused"][aria-label*="waiting for you"]|)
    assert has_element?(view, ~s|a#tasks-next[title*="waiting for you"]|)

    view |> element("a#tasks-next") |> render_click()
    assert_patch(view, ~p"/?page=2")
    assert has_element?(view, "#task-#{old.id}", "waiting")
    refute has_element?(view, ~s|a#tasks-next[data-tone]|)
    assert has_element?(view, "h3#tasks-group-paused")

    # Answered, it runs again and Next is blue.
    {:ok, _} = Sessions.set_status(old.id, "running")
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, ~s|a#tasks-next[data-tone="running"]|)
  end

  test "on a middle page both buttons show what lies that way", %{conn: conn} do
    for n <- 1..5, do: running("busy #{n}")
    for n <- 1..15, do: waiting("asks #{n}")
    for n <- 1..20, do: finished("done #{n}")
    last = finished("last")
    {:ok, _} = Sessions.cancel(last.id)

    {:ok, view, _html} = live(conn, ~p"/?page=2")
    assert has_element?(view, "#tasks-range", "21 to 40 of 41")

    # Page 1 holds Active and Paused tasks: yellow beats blue.
    assert has_element?(
             view,
             ~s|a#tasks-previous[data-tone="paused"][aria-label*="waiting for you"]|
           )

    # Page 3 holds a finished task: neither colour.
    refute has_element?(view, ~s|a#tasks-next[data-tone]|)
  end

  test "Previous has its dot after the words and Next before them", %{conn: conn} do
    # Page 1 and page 3 each hold something that waits: 20 waiting tasks, 20
    # to separate them (Active ones come first, so they are the middle).
    for n <- 1..20, do: running("busy #{n}")
    for n <- 1..21, do: waiting("asks #{n}")

    {:ok, view, _html} = live(conn, ~p"/?page=2")
    assert has_element?(view, "a#tasks-previous > span.pager-dot:last-child")
    refute has_element?(view, "a#tasks-previous > span.pager-dot:first-child")
    assert has_element?(view, "a#tasks-next > span.pager-dot:first-child")
  end

  test "a queued or starting task is yellow, as on the phone's tasks button", %{conn: conn} do
    for n <- 1..20, do: running("busy #{n}")
    old = create_session(%{name: "queued"})
    {:ok, view, _html} = live(conn, ~p"/?page=2")
    # Queued, listed first: the tasks button's dot is pending (yellow), and
    # so is Previous.
    assert has_element?(view, "#tasks-state[data-state=pending]")
    assert has_element?(view, ~s|a#tasks-previous[data-tone="paused"]|)

    {:ok, _} = Sessions.set_status(old.id, "starting")
    assert has_element?(view, "#tasks-state[data-state=pending]")
    assert has_element?(view, ~s|a#tasks-previous[data-tone="paused"]|)

    {:ok, _} = Sessions.set_status(old.id, "running")
    assert has_element?(view, "#tasks-state[data-state=running]")
    assert has_element?(view, ~s|a#tasks-previous[data-tone="running"]|)
  end

  test "opening the archived group is in the address and starts at the first page", %{conn: conn} do
    tasks = tasks(22)
    archived = Enum.at(tasks, 5)
    {:ok, _} = Sessions.cancel(archived.id)
    {:ok, _} = Sessions.archive(archived.id)

    {:ok, view, _html} = live(conn, ~p"/?page=2")
    assert has_element?(view, "#tasks-range", "21 to 21 of 21")
    assert has_element?(view, "#tasks-group-archived-toggle[aria-expanded=false]")
    refute has_element?(view, "#task-#{archived.id}")

    view |> element("#tasks-group-archived-toggle") |> render_click()
    assert_patch(view, ~p"/?expanded=archived")
    assert has_element?(view, "#tasks-range", "1 to 20 of 22")

    view |> element("a#tasks-next") |> render_click()
    assert_patch(view, ~p"/?page=2&expanded=archived")
    assert has_element?(view, "#tasks-range", "21 to 22 of 22")
    assert has_element?(view, "#task-#{archived.id}", "archived")
  end

  test "archiving a task on the page takes it away and brings the next one up", %{conn: conn} do
    tasks = tasks(21)
    {:ok, view, _html} = live(conn, ~p"/")
    first = hd(tasks)

    {:ok, _} = Sessions.cancel(first.id)
    {:ok, _} = Sessions.archive(first.id)

    assert shown(view) == tasks |> Enum.drop(1) |> ids()
    assert has_element?(view, "#tasks-range", "1 to 20 of 20")
  end
end
