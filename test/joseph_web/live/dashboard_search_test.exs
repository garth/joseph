defmodule JosephWeb.DashboardSearchTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Workspaces.Workspace

  setup do
    stop_sessions_on_exit()
    :ok
  end

  defp shown(view, list \\ "#tasks") do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{list} > [id^=task-], #{list} > [id^=waiting-]")
    |> LazyHTML.attribute("id")
    |> Enum.map(&String.replace(&1, ~r/^(task|waiting)-/, ""))
  end

  defp search(view, text) do
    view |> form("#tasks-search", search: %{text: text}) |> render_change()
  end

  defp archive(task) do
    {:ok, _} = Sessions.cancel(task.id)
    {:ok, _} = Sessions.archive(task.id)
  end

  test "the magnifying glass opens the search, which filters the list", %{conn: conn} do
    report = create_session(%{name: "weekly report"})
    _other = create_session(%{name: "tidy the garden"})
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, ~s(#tasks-search-open[aria-label="Search tasks"]))
    refute has_element?(view, "#tasks-header[data-open]")

    render_hook(view, "open_search", %{})
    assert has_element?(view, "#tasks-header[data-open]")
    assert has_element?(view, ~s(label[for="tasks-search-input"]), "Search tasks")

    search(view, "REPORT")
    assert_patch(view, ~p"/?search=REPORT")
    assert shown(view) == [report.id]
    assert has_element?(view, "#tasks-search-status", "1 task matches “REPORT”.")
    assert has_element?(view, "#tasks-range", "1 to 1 of 1")

    # Closing shows the whole list again, with the magnifying glass.
    render_hook(view, "close_search", %{})
    assert_patch(view, ~p"/")
    refute has_element?(view, "#tasks-header[data-open]")
    assert length(shown(view)) == 2
    assert has_element?(view, "#tasks-search-status", "")
  end

  # The box grows out of the magnifying glass and shrinks back into it, so
  # the button, the field and the one glass share a box in a row of their
  # own, and the field is hidden without display: none, which could not be
  # animated. The buttons beside it stay outside that row.
  test "the search opens and closes in one box beside fixed buttons", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#tasks-search-row #tasks-search-box #tasks-search-open")
    assert has_element?(view, "#tasks-search-box #tasks-search #tasks-search-input")
    assert has_element?(view, "#tasks-search-box > .hero-magnifying-glass")
    refute has_element?(view, "#tasks-search-row #toggle-archived")
    refute has_element?(view, "#tasks-search-row #toggle-order")
    refute has_element?(view, "#tasks-search.hidden")
    assert has_element?(view, ~s(#tasks-search-open[aria-expanded="false"]))

    render_hook(view, "open_search", %{})

    assert has_element?(
             view,
             ~s(#tasks-header[data-open] #tasks-search-open[aria-expanded="true"])
           )

    refute has_element?(view, "#tasks-search.hidden")

    render_hook(view, "close_search", %{})
    refute has_element?(view, "#tasks-header[data-open]")
    assert has_element?(view, ~s(#tasks-search-open[aria-expanded="false"]))
  end

  test "it finds the repository and the branch", %{conn: conn} do
    workspace =
      Repo.insert!(%Workspace{type: "repo", repo: "site", branch: "fix-menu", path: "/nowhere"})

    in_repo = create_session(%{name: "a task", workspace_id: workspace.id})
    create_session(%{name: "another task"})
    {:ok, view, _html} = live(conn, ~p"/")

    search(view, "site")
    assert shown(view) == [in_repo.id]
    search(view, "menu")
    assert shown(view) == [in_repo.id]
  end

  test "a search in the address survives a reload, open with its text", %{conn: conn} do
    match = create_session(%{name: "weekly report"})
    create_session(%{name: "other"})

    {:ok, view, _html} = live(conn, ~p"/?search=report")
    assert has_element?(view, "#tasks-header[data-open]")
    assert has_element?(view, ~s(#tasks-search-input[value="report"]))
    assert shown(view) == [match.id]
  end

  test "the pager steps through the matches, and a new search starts at page 1", %{
    conn: conn
  } do
    for n <- 1..25, do: create_session(%{name: "match #{n}"})
    for n <- 1..5, do: create_session(%{name: "other #{n}"})
    matches = [search: "match", order: :newest] |> Tasks.list_tasks() |> Enum.map(& &1.id)

    {:ok, view, _html} = live(conn, ~p"/")
    search(view, "match")
    assert_patch(view, ~p"/?search=match")
    assert has_element?(view, "#tasks-range", "1 to 20 of 25")
    assert shown(view) == Enum.take(matches, 20)

    view |> element("a#tasks-next") |> render_click()
    assert_patch(view, ~p"/?page=2&search=match")
    assert shown(view) == Enum.drop(matches, 20)
    assert has_element?(view, "#tasks-range", "21 to 25 of 25")

    search(view, "match 1")
    assert_patch(view, ~p"/?search=match+1")
    # Each word anywhere: match 1, 10 to 19 and 21.
    assert has_element?(view, "#tasks-range", "1 to 12 of 12")
  end

  test "opening the archived group keeps the search", %{conn: conn} do
    live_task = create_session(%{name: "live report"})
    old = create_session(%{name: "old report"})
    archive(old)

    {:ok, view, _html} = live(conn, ~p"/?search=report")
    assert shown(view) == [live_task.id]
    assert has_element?(view, "#tasks-group-archived-count", "1")

    view |> element("#tasks-group-archived-toggle") |> render_click()
    assert_patch(view, ~p"/?expanded=archived&search=report")
    assert Enum.sort(shown(view)) == Enum.sort([live_task.id, old.id])
    assert has_element?(view, ~s(#tasks-search-input[value="report"]))

    search(view, "old")
    assert_patch(view, ~p"/?expanded=archived&search=old")
    assert shown(view) == [old.id]

    view |> element("#tasks-group-archived-toggle") |> render_click()
    assert_patch(view, ~p"/?search=old")
    assert shown(view) == []
    refute has_element?(view, "#tasks-no-match")
    assert has_element?(view, "#tasks-group-archived-count", "1")
  end

  test "no matches says so, not that there are no tasks", %{conn: conn} do
    create_session(%{name: "a task"})
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#tasks-no-match")

    search(view, "zzz")
    assert has_element?(view, "#tasks-no-match", "No tasks match “zzz”.")
    assert has_element?(view, "#tasks-search-status", "No tasks match “zzz”.")
    assert has_element?(view, "#tasks[data-searching]")
    refute has_element?(view, "#tasks-pager")
  end

  test "LIKE wildcards are plain characters", %{conn: conn} do
    match = create_session(%{name: "100% done"})
    create_session(%{name: "1000 done"})
    {:ok, view, _html} = live(conn, ~p"/")

    search(view, "100%")
    assert shown(view) == [match.id]
  end

  test "the pager colours follow the search", %{conn: conn} do
    for n <- 1..21, do: create_session(%{name: "filler #{n}"})
    {:ok, waiting} = Sessions.create_session(%{kind: "worker", name: "waiting report"})
    {:ok, waiting_other} = Sessions.create_session(%{kind: "worker", name: "waiting other"})

    for task <- [waiting, waiting_other] do
      {:ok, _} = Sessions.set_status(task.id, "starting")
      {:ok, _} = Sessions.set_status(task.id, "running")
      {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Which?")
    end

    # They are the newest, so they are before page 2.
    {:ok, view, _html} = live(conn, ~p"/?page=2")
    assert has_element?(view, ~s|a#tasks-previous[data-tone="paused"]|)

    search(view, "report")
    refute has_element?(view, ~s|#tasks-previous[data-tone]|)
    assert shown(view) == [waiting.id]

    search(view, "filler")
    refute has_element?(view, ~s|#tasks-previous[data-tone]|)
  end

  test "live updates while searching", %{conn: conn} do
    match = create_session(%{name: "report one"})
    {:ok, view, _html} = live(conn, ~p"/?search=report")
    assert shown(view) == [match.id]

    # A new task that matches joins the list; one that does not stays out.
    new = create_session(%{name: "report two"})
    create_session(%{name: "something else"})
    assert shown(view) == [new.id, match.id]
    assert has_element?(view, "#tasks-search-status", "2 tasks match “report”.")

    # An archived task stops matching.
    archive(new)
    assert shown(view) == [match.id]
  end
end
