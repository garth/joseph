defmodule JosephWeb.DashboardMotionTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Sessions

  setup do
    stop_sessions_on_exit()
    :ok
  end

  # The browser animates what comes and goes in the list (the `TaskMotion`
  # hook) only when the server says the change is a live one.

  test "the first load moves nothing, and each card names its group", %{conn: conn} do
    session = create_session(%{name: "first"})
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#tasks[phx-hook=TaskMotion][data-motion=off]")
    assert has_element?(view, "#task-#{session.id}[data-group=queued]")
    assert has_element?(view, "#tasks-empty[data-motion-skip]")
  end

  test "a task that comes or changes group moves", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    session = create_session(%{name: "new"})
    assert has_element?(view, "#task-#{session.id}[data-group=queued]")
    assert has_element?(view, "#tasks[data-motion=on]")

    {:ok, _} = Sessions.set_status(session.id, "starting")
    assert has_element?(view, "#task-#{session.id}[data-group=active]")
    assert has_element?(view, "#tasks[data-motion=on]")
  end

  test "a group opened or closed moves, and stays where the reader is", %{conn: conn} do
    create_session(%{name: "queued"})
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#tasks-group-queued-toggle") |> render_click()
    assert_patch(view, ~p"/?collapsed=queued")
    assert has_element?(view, "#tasks[data-motion=on]")
    refute_push_event(view, "tasks:page", %{})
  end

  test "another page or a search draws the list afresh", %{conn: conn} do
    for number <- 1..21, do: create_session(%{name: "task-#{number}"})
    {:ok, view, _html} = live(conn, ~p"/")

    # A live change first, so that the flag has something to turn off.
    create_session(%{name: "one more"})
    assert has_element?(view, "#tasks[data-motion=on]")

    view |> element("a#tasks-next") |> render_click()
    assert_patch(view, ~p"/?page=2")
    assert has_element?(view, "#tasks[data-motion=off]")
    assert_push_event(view, "tasks:page", %{})

    view |> element("a#tasks-previous") |> render_click()
    create_session(%{name: "and another"})
    assert has_element?(view, "#tasks[data-motion=on]")

    render_patch(view, ~p"/?search=task-2")
    assert has_element?(view, "#tasks[data-motion=off]")
  end
end
