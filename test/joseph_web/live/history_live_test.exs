defmodule JosephWeb.HistoryLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Reactions
  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{session: session}
  end

  defp say(session, text, opts \\ []) do
    {:ok, event} =
      Tasks.notify_user(
        Sessions.get_session(session.id),
        text,
        opts[:about] || [],
        opts[:reactions]
      )

    event
  end

  defp tell(text) do
    {:ok, _input} = Coordinator.send_message(text)
    session = Sessions.coordinator()
    :ok = Sessions.signal(session.id, "turn_ended")
    session
  end

  defp reset do
    {:ok, session} = Coordinator.restart()
    :ok = Sessions.signal(session.id, "ready")
    session
  end

  defp seq(session, type) do
    session.id
    |> Sessions.list_events()
    |> Enum.filter(&(&1.type == type))
    |> List.last()
    |> Map.fetch!(:seq)
  end

  test "is in the menu and the header", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/history")

    assert has_element?(view, "#app-menu a#menu-history[href='/history'][aria-current='page']")
    assert has_element?(view, "#nav-history[href='/history'][aria-current='page']")
  end

  test "lists the conversations newest first, with how each ended", %{
    conn: conn,
    session: first
  } do
    tell("Is the backup done?")
    say(first, "Yes.")
    reset()

    {:ok, view, _html} = live(conn, ~p"/history")

    assert has_element?(view, "#conversations > li:first-child#conversation-2")
    assert has_element?(view, "#conversation-2-ended", "Current")
    assert has_element?(view, "#conversation-1", "Is the backup done?")
    assert has_element?(view, "#conversation-1-ended", "Reset")
    assert has_element?(view, "#conversation-1-count", "2 messages")
    assert has_element?(view, "#conversation-1-end")
    refute has_element?(view, "#conversation-2-end")
    refute has_element?(view, "#history-pager")

    view |> element("#conversation-1 a") |> render_click()
    assert_redirect(view, ~p"/history/1")
  end

  test "pages a long list", %{conn: conn} do
    for _ <- 1..21, do: reset()

    {:ok, view, _html} = live(conn, ~p"/history")
    assert has_element?(view, "#conversation-22")
    refute has_element?(view, "#conversation-2")
    assert has_element?(view, "#history-newer[aria-disabled]")

    view |> element("#history-older") |> render_click()
    assert_patch(view, ~p"/history?page=2")
    assert has_element?(view, "#conversation-1")
    refute has_element?(view, "#conversation-22")

    # A page past the end goes to the last.
    {:ok, view, _html} = live(conn, ~p"/history?page=2")
    assert has_element?(view, "#conversation-1")
  end

  test "shows a past conversation read-only, in the conversation's style", %{
    conn: conn,
    session: first
  } do
    tell("Merge the pricing branch")
    user = seq(first, "input_queued")
    {:ok, _} = Reactions.react_to_user(Sessions.get_session(first.id), "👍")

    asked =
      say(first, "Merge **it**? See [the PR](https://example.com/pr/1).", reactions: ["👍", "👎"])

    {:ok, _} = Sessions.append_event(first.id, %{type: "compacted", payload: %{}})
    reset()

    {:ok, view, _html} = live(conn, ~p"/history/1")

    assert has_element?(view, "h1", "Conversation 1")
    assert has_element?(view, "#history-ended", "Reset")
    assert has_element?(view, "#messages-#{user}", "Merge the pricing branch")
    assert has_element?(view, "#messages-#{user}-reaction", "👍")
    assert has_element?(view, "#messages-#{asked.seq} .markdown strong", "it")
    assert has_element?(view, "#messages-#{asked.seq} a[href='https://example.com/pr/1']")

    # The answers it offered are shown and cannot be chosen.
    assert has_element?(view, "#messages-#{asked.seq}-reactions[aria-label='Answers offered']")
    assert has_element?(view, "#messages-#{asked.seq}-reactions-0[disabled]")
    refute has_element?(view, "#messages-#{asked.seq}-reactions-0[phx-click]")

    assert has_element?(view, "#history-messages [data-marker='compacted']", "compacted")
    refute has_element?(view, "#history-live")
    assert has_element?(view, "#history-session[href='/sessions/#{first.id}']")
    assert has_element?(view, "#history-previous[aria-disabled]")
    assert has_element?(view, "#history-next[href='/history/2']")
    refute has_element?(view, "#message-form")
  end

  test "follows the conversation in use as messages arrive", %{conn: conn, session: session} do
    {:ok, view, _html} = live(conn, ~p"/history/1")
    assert has_element?(view, "#history-ended", "Current")
    assert has_element?(view, "#history-live[href='/']")
    assert has_element?(view, "#history-messages-empty")

    event = say(session, "A new message")
    assert has_element?(view, "#messages-#{event.seq}", "A new message")

    reset()
    assert has_element?(view, "#history-ended", "Reset")
  end

  test "keeps its header up to date: counts, how it ended and the later conversation", %{
    conn: conn,
    session: session
  } do
    say(session, "One")
    {:ok, view, _html} = live(conn, ~p"/history/1")
    assert has_element?(view, "#history-count", "1 message")
    assert has_element?(view, "#history-next[aria-disabled]")

    say(session, "Two")
    tell("Three")
    assert has_element?(view, "#history-count", "3 messages")

    {:ok, _} = Sessions.append_event(session.id, %{type: "compacted", payload: %{}})
    assert has_element?(view, "#history-compactions", "compacted once")

    reset()
    assert has_element?(view, "#history-ended", "Reset")
    assert has_element?(view, "#history-end")
    refute has_element?(view, "#history-live")
    assert has_element?(view, "#history-next[href='/history/2']")
  end

  test "an ended conversation's page learns of the next one when it begins", %{
    conn: conn,
    session: first
  } do
    tell("Hello")
    {:ok, _} = Sessions.set_status(first.id, "failed")

    {:ok, view, _html} = live(conn, ~p"/history/1")
    assert has_element?(view, "#history-ended", "Failed")
    assert has_element?(view, "#history-next[aria-disabled]")

    {:ok, _second} = Coordinator.ensure_started()
    assert has_element?(view, "#history-next[href='/history/2']")
  end

  test "draws an event it has already read once, and a newer one as it comes", %{
    conn: conn,
    session: session
  } do
    first = say(session, "First")
    {:ok, view, _html} = live(conn, ~p"/history/1")

    # The page read the log after it subscribed, so an event it already
    # has that reaches it again (the subscription's catch-up, or a late
    # broadcast) is passed over, and its count is not raised twice.
    stale = %{first | payload: %{"message" => "Changed since"}}
    send(view.pid, {:session_event, stale})
    assert has_element?(view, "#messages-#{first.seq}", "First")
    refute has_element?(view, "#history-messages", "Changed since")

    second = say(session, "Second")
    assert has_element?(view, "#messages-#{second.seq}", "Second")
    assert has_element?(view, "#history-count", "2 messages")
  end

  test "reads a long conversation a window at a time", %{conn: conn, session: session} do
    events = for n <- 1..230, do: say(session, "Line #{n}")
    reset()

    {:ok, view, _html} = live(conn, ~p"/history/1")
    oldest_shown = Enum.at(events, 30)
    refute has_element?(view, "#messages-#{Enum.at(events, 29).seq}")
    assert has_element?(view, "#messages-#{oldest_shown.seq}", "Line 31")
    assert has_element?(view, "#messages-#{List.last(events).seq}", "Line 230")
    refute has_element?(view, "#history-later")

    view |> element("#history-earlier") |> render_click()
    assert has_element?(view, "#messages-#{hd(events).seq}", "Line 1")
    refute has_element?(view, "#history-earlier")

    # A search hit opens round its message, with what lies after it a
    # button away.
    middle = Enum.at(events, 9)
    {:ok, view, _html} = live(conn, ~p"/history/1?at=#{middle.seq}")
    assert has_element?(view, "#messages-#{middle.seq}[data-target='true']")
    refute has_element?(view, "#messages-#{List.last(events).seq}")

    view |> element("#history-later") |> render_click()
    assert has_element?(view, "#messages-#{List.last(events).seq}", "Line 230")
    refute has_element?(view, "#history-later")
  end

  @tag :logged_out
  test "needs a logged-in browser", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/history")
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/history/1")
  end

  test "an unknown conversation goes back to the list", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/history"}}} = live(conn, ~p"/history/99")
    assert {:error, {:live_redirect, %{to: "/history"}}} = live(conn, ~p"/history/nope")
  end

  test "searches every conversation and leads to the message", %{conn: conn, session: first} do
    tell("Check the photo backup")
    second = reset()
    hit = say(second, "The photo backup ran at 04:10.")

    {:ok, view, _html} = live(conn, ~p"/history")

    view |> form("#history-search", search: %{q: "photo backup"}) |> render_change()
    assert_patch(view, ~p"/history?q=photo+backup")

    assert has_element?(view, "#history-hits-title", "2 messages found")
    assert has_element?(view, "#hit-2-#{hit.seq} mark", "backup")
    assert has_element?(view, "#hit-1-#{seq(first, "input_queued")}", "Conversation 1")

    view |> element("#hit-2-#{hit.seq} a") |> render_click()
    assert_redirect(view, ~p"/history/2?at=#{hit.seq}")

    {:ok, view, _html} = live(conn, ~p"/history/2?at=#{hit.seq}")
    assert has_element?(view, "#history-messages[data-target='messages-#{hit.seq}']")
    assert has_element?(view, "#messages-#{hit.seq}[data-target='true']")

    {:ok, view, _html} = live(conn, ~p"/history?q=zebra")
    assert has_element?(view, "#history-no-hits")

    {:ok, view, _html} = live(conn, ~p"/history?q=a+b+c+d+e+f+g+h+i")
    assert has_element?(view, "#history-too-many-words")
    refute has_element?(view, "#history-no-hits")
  end
end
