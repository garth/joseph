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

  # The conversation moves the same way (`data-motion` on `#messages`, which
  # the `ScrollBottom` hook passes to `ListMotion`): a message that arrives
  # live grows in, and a conversation read afresh does not move.
  describe "the conversation" do
    setup do
      {:ok, coordinator} = Joseph.Coordinator.ensure_started()
      :ok = Sessions.signal(coordinator.id, "ready")
      %{coordinator: coordinator}
    end

    defp say(coordinator, text, topics \\ nil) do
      joseph = Sessions.get_session(coordinator.id)
      {:ok, event} = Joseph.Tasks.notify_user(joseph, text, nil, nil, topics)
      event.seq
    end

    test "the first load moves nothing", %{conn: conn, coordinator: coordinator} do
      seq = say(coordinator, "Already here.")
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#messages[phx-hook=ScrollBottom][data-motion=off]")
      assert has_element?(view, "#messages-#{seq}")
      assert has_element?(view, "#messages-empty[data-motion-skip]")
    end

    test "a message that arrives live moves, Joseph's and the user's", %{
      conn: conn,
      coordinator: coordinator
    } do
      {:ok, view, _html} = live(conn, ~p"/")

      seq = say(coordinator, "Hello from Joseph.")
      assert has_element?(view, "#messages-#{seq}")
      assert has_element?(view, "#messages[data-motion=on]")

      view |> form("#message-form", message: %{body: "Hello back."}) |> render_submit()
      assert has_element?(view, "#messages > div[data-own]", "Hello back.")
      assert has_element?(view, "#messages[data-motion=on]")
    end

    test "a change of filter draws the conversation afresh", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])

      calendar =
        Enum.find_value(Joseph.Topics.list(coordinator.id), &(&1.name == "Calendar" && &1.id))

      {:ok, view, _html} = live(conn, ~p"/")
      say(coordinator, "Another one.")
      assert has_element?(view, "#messages[data-motion=on]")

      render_patch(view, ~p"/?topic=#{calendar}")
      assert has_element?(view, "#messages[data-motion=off]")

      # A message that arrives in the view live moves too.
      say(coordinator, "More on the calendar.", ["Calendar"])
      assert has_element?(view, "#messages[data-motion=on]")
      render_patch(view, ~p"/")
      assert has_element?(view, "#messages[data-motion=off]")
    end
  end
end
