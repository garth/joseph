defmodule JosephWeb.HistoryLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.History.Masks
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

    # Pictures and documents open over the page here too.
    assert has_element?(view, "#image-viewer[phx-hook=ImageViewer]")
    assert has_element?(view, "#markdown-viewer[phx-hook=MarkdownViewer][phx-update=ignore]")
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

  test "counts every message once while messages arrive as the page opens", %{
    conn: conn,
    session: session
  } do
    say(session, "Before")

    # Messages written while the page subscribes and reads: each is either
    # in what it read and counted there, or comes from the subscription
    # and is counted then, never both and never neither.
    writer = Task.async(fn -> for n <- 1..30, do: say(session, "During #{n}") end)
    {:ok, view, _html} = live(conn, ~p"/history/1")
    Task.await(writer)

    # Every broadcast reached the page before this render asks it.
    assert has_element?(view, "#history-count", "31 messages")

    say(session, "After")
    total = Joseph.History.counts(session.id).messages
    assert total == 32
    assert has_element?(view, "#history-count", "#{total} messages")

    html = render(view)

    assert html
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("#history-messages > [id^='messages-']")
           |> Enum.count() ==
             total
  end

  test "learns of a later conversation that begins as the page opens", %{conn: conn} do
    tell("Hello")

    resetter = Task.async(fn -> reset() end)
    {:ok, view, _html} = live(conn, ~p"/history/1")
    Task.await(resetter)

    assert has_element?(view, "#history-ended", "Reset")
    assert has_element?(view, "#history-next[href='/history/2']")
  end

  test "an ended conversation's page stops following once the next has begun", %{
    conn: conn,
    session: first
  } do
    tell("Hello")
    {:ok, _} = Sessions.set_status(first.id, "failed")

    {:ok, view, _html} = live(conn, ~p"/history/1")
    assert view.pid in subscribers()

    {:ok, _second} = Coordinator.ensure_started()
    assert has_element?(view, "#history-next[href='/history/2']")
    refute view.pid in subscribers()

    # A page opened after that does not follow at all.
    {:ok, view, _html} = live(conn, ~p"/history/1")
    refute view.pid in subscribers()

    # The conversation in use is always followed.
    {:ok, view, _html} = live(conn, ~p"/history/2")
    assert view.pid in subscribers()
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

  test "holds 400 messages at most, and pages back to what left", %{
    conn: conn,
    session: session
  } do
    events = for n <- 1..450, do: say(session, "Line #{n}")

    shown = fn view ->
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#history-messages > [id^='messages-']")
      |> Enum.count()
    end

    reset()

    {:ok, view, _html} = live(conn, ~p"/history/1")
    assert shown.(view) == 200

    view |> element("#history-earlier") |> render_click()
    assert shown.(view) == 400
    refute has_element?(view, "#history-later")

    # Back to the start: the newest leave the page.
    view |> element("#history-earlier") |> render_click()
    assert shown.(view) == 400
    assert has_element?(view, "#messages-#{hd(events).seq}", "Line 1")
    refute has_element?(view, "#messages-#{List.last(events).seq}")
    refute has_element?(view, "#history-earlier")
    assert has_element?(view, "#history-later")

    # And on again: the oldest leave.
    view |> element("#history-later") |> render_click()
    assert shown.(view) == 400
    assert has_element?(view, "#messages-#{List.last(events).seq}", "Line 450")
    refute has_element?(view, "#messages-#{hd(events).seq}")
    assert has_element?(view, "#history-earlier")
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
    # The page searches the masked copies, which the masker makes.
    Masks.sweep()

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

  test "a search that stopped short says so and offers each conversation", %{
    conn: conn,
    session: first
  } do
    tell("The needle is here")
    for n <- 1..10, do: say(first, "Hay #{n}")
    second = reset()
    for n <- 1..10, do: say(second, "Hay #{n}")
    Masks.sweep()

    Application.put_env(:joseph, :history_scan_events, 5)
    on_exit(fn -> Application.delete_env(:joseph, :history_scan_events) end)

    {:ok, view, _html} = live(conn, ~p"/history?q=needle")
    assert has_element?(view, "#history-no-hits", "The search stopped there")
    assert has_element?(view, "#history-search-partial")
    assert has_element?(view, "#history-search-in-2")

    view |> element("#history-search-in-1") |> render_click()
    assert_patch(view, ~p"/history?q=needle&in=1")
    Application.delete_env(:joseph, :history_scan_events)

    {:ok, view, _html} = live(conn, ~p"/history?q=needle&in=1")
    assert has_element?(view, "#history-scope", "conversation 1")
    assert has_element?(view, "#history-hits-title", "1 message found")
    refute has_element?(view, "#history-search-partial")

    view |> element("#history-scope-clear") |> render_click()
    assert_patch(view, ~p"/history?q=needle")

    assert {:error, {:live_redirect, %{to: "/history?q=needle", flash: flash}}} =
             live(conn, ~p"/history?q=needle&in=9")

    assert flash["error"] == "There is no conversation 9."
  end

  test "a search that cannot place a late message says so, not that it stopped", %{
    conn: conn,
    session: first
  } do
    say(first, "needle in the first")
    second = reset()
    say(second, "needle in the second")

    # An older release let the first conversation write after the reset.
    Joseph.Repo.insert!(%Sessions.Event{
      session_id: first.id,
      seq: Joseph.History.last_seq(first.id) + 1,
      type: "user_notified",
      sender: "server",
      payload: %{"message" => "needle written late"}
    })

    Masks.sweep()
    {:ok, view, _html} = live(conn, ~p"/history?q=needle")
    assert has_element?(view, "#history-search-misplaced", "conversation 1")
    assert has_element?(view, "#history-search-partial", "to see its messages in order")
    refute has_element?(view, "#history-search-partial", "The search stopped")
    assert has_element?(view, "#history-search-in-1")
  end

  test "a search that stopped at its limit says so, even where it also met a late message", %{
    conn: conn,
    session: first
  } do
    say(first, "needle in the first")
    second = reset()
    say(second, "needle in the second")

    # An older release let the first conversation write after the reset: a
    # hit, then five messages that are not.
    for text <- ["needle written late" | Enum.map(1..5, &"Hay #{&1}")] do
      Joseph.Repo.insert!(%Sessions.Event{
        session_id: first.id,
        seq: Joseph.History.last_seq(first.id) + 1,
        type: "user_notified",
        sender: "server",
        payload: %{"message" => text}
      })
    end

    # Enough to read the second conversation and the first's late messages,
    # and the event that ended it, and no further.
    budget = Joseph.History.last_seq(second.id) + 7
    Application.put_env(:joseph, :history_scan_events, budget)
    on_exit(fn -> Application.delete_env(:joseph, :history_scan_events) end)

    Masks.sweep()
    {:ok, view, _html} = live(conn, ~p"/history?q=needle")
    assert has_element?(view, "#history-search-partial", "The search stopped")
    assert has_element?(view, "#history-search-partial", "to go further back")
    assert has_element?(view, "#history-search-in-1")
  end

  defp subscribers do
    for {pid, _value} <- Registry.lookup(Joseph.PubSub, "sessions"), do: pid
  end
end
