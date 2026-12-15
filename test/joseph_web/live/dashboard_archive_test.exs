defmodule JosephWeb.DashboardArchiveTest do
  # The archive and unarchive buttons on the task cards, past the plain
  # round trip that dashboard_live_test.exs covers.
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Preferences
  alias Joseph.Sessions
  alias Joseph.Sessions.Cleanup

  setup do
    stop_sessions_on_exit()
  end

  # A task with no workspace starts in a directory of its own, which its
  # card is about once it is archived.
  defp finished(name, workspace_id \\ nil) do
    session = create_session(%{name: name, workspace_id: workspace_id})
    if workspace_id == nil, do: File.mkdir_p!(Joseph.Workspaces.private_dir(session.id))
    {:ok, _} = Sessions.set_status(session.id, "starting")
    {:ok, _} = Sessions.set_status(session.id, "running")
    {:ok, session} = Sessions.set_status(session.id, "completed")
    session
  end

  defp flash_error(view), do: view |> element("#flash-error") |> render()

  test "a crafted archive or unarchive is refused in words", %{conn: conn} do
    running = running_session(%{name: "busy"})
    {:ok, joseph} = Sessions.create_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, view, _html} = live(conn, ~p"/")

    render_hook(view, "archive", %{"id" => running.id})
    assert flash_error(view) =~ "A task that is running cannot be archived"
    refute flash_error(view) =~ "invalid_transition"
    assert %{status: "running"} = Sessions.get_session(running.id)

    render_hook(view, "unarchive", %{"id" => running.id})
    assert flash_error(view) =~ "That task is not archived"

    render_hook(view, "archive", %{"id" => Ecto.UUID.generate()})
    assert flash_error(view) =~ "That task no longer exists."

    render_hook(view, "archive", %{"id" => joseph.id})
    assert flash_error(view) =~ "That task no longer exists."
    refute Sessions.get_session(joseph.id).status == "archived"

    # With no ID, or not a string, nothing breaks.
    render_hook(view, "archive", %{})
    render_hook(view, "unarchive", %{"id" => 12})
    assert flash_error(view) =~ "That task no longer exists."
    assert Process.alive?(view.pid)
  end

  test "an archive says what it did and where the focus goes", %{conn: conn} do
    Application.put_env(:joseph, :card_action_bounce_ms, 0)
    task = finished("fix-login")
    {:ok, view, _html} = live(conn, ~p"/?expanded=archived")
    card = "task-#{task.id}"

    view |> element("##{card}-archive") |> render_click()
    assert_push_event(view, "tasks:acted", %{card: ^card, button: "unarchive"})
    assert has_element?(view, "#tasks-action-status", "Archived fix-login.")
    assert has_element?(view, "##{card}-unarchive")

    view |> element("##{card}-unarchive") |> render_click()
    assert_push_event(view, "tasks:acted", %{card: ^card, button: "archive"})
    assert has_element?(view, "#tasks-action-status", "Unarchived fix-login.")
  end

  test "a second tap on the swapped button is ignored for a moment", %{conn: conn} do
    Application.put_env(:joseph, :card_action_bounce_ms, 60_000)
    on_exit(fn -> Application.put_env(:joseph, :card_action_bounce_ms, 0) end)

    task = finished("fix-login")
    other = finished("other")
    {:ok, view, _html} = live(conn, ~p"/?expanded=archived")

    view |> element("#task-#{task.id}-archive") |> render_click()
    view |> element("#task-#{task.id}-unarchive") |> render_click()
    assert %{status: "archived"} = Sessions.get_session(task.id)

    # Another card's button is not held up.
    view |> element("#task-#{other.id}-archive") |> render_click()
    assert %{status: "archived"} = Sessions.get_session(other.id)
  end

  test "a second tap on the card that moved up into an archived one's place is ignored",
       %{conn: conn} do
    Application.put_env(:joseph, :card_action_bounce_ms, 60_000)
    on_exit(fn -> Application.put_env(:joseph, :card_action_bounce_ms, 0) end)

    task = finished("fix-login")
    other = finished("other")
    {:ok, view, _html} = live(conn, ~p"/")

    # Archived tasks are not shown, so the card leaves the list and the
    # next one takes its place under the finger.
    view |> element("#task-#{task.id}-archive") |> render_click()
    assert %{status: "archived"} = Sessions.get_session(task.id)
    refute has_element?(view, "#task-#{task.id}")

    view |> element("#task-#{other.id}-archive") |> render_click()
    assert %{status: "completed"} = Sessions.get_session(other.id)

    # A tap after the moment has passed archives it.
    Application.put_env(:joseph, :card_action_bounce_ms, 0)
    view |> element("#task-#{other.id}-archive") |> render_click()
    assert %{status: "archived"} = Sessions.get_session(other.id)
  end

  test "an archived card says when its files go, and when they have gone", %{conn: conn} do
    {:ok, 7} = Preferences.put_archive_days(7)
    task = finished("fix-login")
    {:ok, _} = Sessions.archive(task.id)

    {:ok, view, _html} = live(conn, ~p"/?expanded=archived")
    card = "#task-#{task.id}"
    assert has_element?(view, "#{card}-files", "Files kept until")
    assert has_element?(view, "#{card}-files-due")

    later = DateTime.add(DateTime.utc_now(), 8, :day)
    assert Cleanup.sweep(later) == [task.id]
    assert has_element?(view, "#{card}-files", "Files removed")

    # Back out of the archive, the line goes.
    view |> element("#{card}-unarchive") |> render_click()
    refute has_element?(view, "#{card}-files")
  end

  test "an archived card does not promise a date the low-disk clean-up can cut short",
       %{conn: conn} do
    {:ok, 7} = Preferences.put_archive_days(7)
    before = Application.get_env(:joseph, :archive)
    Application.put_env(:joseph, :archive, Keyword.put(before, :low_disk_percent, 10))
    on_exit(fn -> Application.put_env(:joseph, :archive, before) end)

    task = finished("fix-login")
    {:ok, _} = Sessions.archive(task.id)

    {:ok, view, _html} = live(conn, ~p"/?expanded=archived")
    assert has_element?(view, "#task-#{task.id}-files", "unless disk space runs low")
    assert has_element?(view, "#task-#{task.id}-files-due")
  end

  test "an archived card does not say its files are gone while another task uses them",
       %{conn: conn} do
    {:ok, 7} = Preferences.put_archive_days(7)
    {:ok, workspace} = Joseph.Workspaces.create(%{type: "scratch"})
    task = finished("first", workspace.id)
    other = finished("second", workspace.id)
    {:ok, _} = Sessions.archive(task.id)

    {:ok, view, _html} = live(conn, ~p"/?expanded=archived")
    card = "#task-#{task.id}"
    later = DateTime.add(DateTime.utc_now(), 8, :day)
    assert Cleanup.sweep(later) == [task.id]
    assert File.dir?(workspace.path)
    assert has_element?(view, "#{card}-files", "Files kept while another task uses them")

    {:ok, _} = Sessions.archive(other.id)
    assert Cleanup.sweep(later) == [other.id]
    refute File.exists?(workspace.path)
    assert has_element?(view, "#{card}-files", "Files removed")
  end

  test "a task unarchived elsewhere is put right on a later page of archived tasks",
       %{conn: conn} do
    oldest = finished("oldest")
    for n <- 1..21, do: finished("filler #{n}")
    {:ok, _} = Sessions.archive(oldest.id)

    {:ok, view, _html} = live(conn, ~p"/?page=2&expanded=archived")
    assert has_element?(view, "#task-#{oldest.id}-unarchive")

    {:ok, _} = Sessions.unarchive(oldest.id)
    assert has_element?(view, "#task-#{oldest.id}", "completed")
    assert has_element?(view, "#task-#{oldest.id}-archive")
    refute has_element?(view, "#task-#{oldest.id}-unarchive")
    assert has_element?(view, "#tasks-range", "Page 2 of 2")
  end

  test "the session page's archive does not promise the days", %{conn: conn} do
    {:ok, 7} = Preferences.put_archive_days(7)
    task = finished("fix-login")
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    assert has_element?(view, "#archive-session[data-confirm-detail*='kept for 7 days']")

    assert has_element?(
             view,
             "#archive-session[data-confirm-detail*='sooner if the disk runs short']"
           )
  end

  test "the session page's archive says what becomes of the files the task has",
       %{conn: conn} do
    {:ok, 7} = Preferences.put_archive_days(7)

    # A scratch area its own time removed before the archive.
    {:ok, scratch} = Joseph.Workspaces.create(%{type: "scratch"})
    removed = finished("removed", scratch.id)
    expired = DateTime.add(DateTime.utc_now(), scratch.ttl + 60, :second)
    assert scratch.id in Enum.map(Joseph.Workspaces.sweep(expired), & &1.id)

    {:ok, view, _html} = live(conn, ~p"/sessions/#{removed.id}")
    assert has_element?(view, "#archive-session[data-confirm-detail*='removed already']")
    refute has_element?(view, "#archive-session[data-confirm-detail*='Unarchive it before then']")

    # A named workspace, which is never removed.
    {:ok, named} =
      Joseph.Workspaces.create(%{
        type: "named",
        name: "kept-#{System.unique_integer([:positive])}"
      })

    on_exit(fn -> File.rm_rf(named.path) end)
    owner = finished("named", named.id)

    {:ok, view, _html} = live(conn, ~p"/sessions/#{owner.id}")
    assert has_element?(view, "#archive-session[data-confirm-detail*='named workspace stays']")
    refute has_element?(view, "#archive-session[data-confirm-detail*='removed']")
  end

  test "an archived card says nothing of removal once its area is promoted",
       %{conn: conn} do
    {:ok, 7} = Preferences.put_archive_days(7)
    {:ok, workspace} = Joseph.Workspaces.create(%{type: "scratch"})
    task = finished("promoted", workspace.id)
    {:ok, _} = Sessions.archive(task.id)

    {:ok, view, _html} = live(conn, ~p"/?expanded=archived")
    assert has_element?(view, "#task-#{task.id}-files", "Files kept until")

    {:ok, named} =
      Joseph.Workspaces.promote(workspace, "kept-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf(named.path) end)
    refute has_element?(view, "#task-#{task.id}-files")
  end

  test "the session page refuses in words too", %{conn: conn} do
    task = finished("fix-login")
    {:ok, view, _html} = live(conn, ~p"/sessions/#{task.id}")

    render_hook(view, "cancel", %{})
    assert flash_error(view) =~ "A task that is completed cannot be cancelled."
    refute flash_error(view) =~ "invalid_transition"
  end
end
