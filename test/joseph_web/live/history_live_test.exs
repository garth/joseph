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

  describe "a page that connects again" do
    # The numbers of the messages on the page, in order.
    defp on_page(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#history-messages > [id^='messages-']")
      |> Enum.map(&(&1 |> LazyHTML.attribute("id") |> hd()))
      |> Enum.map(fn "messages-" <> seq -> String.to_integer(seq) end)
    end

    # The place the page would send as it joins again: what its list of
    # messages carries, as assets/js/place.js reads it.
    defp place(view) do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#history-messages[data-place]")
      |> LazyHTML.attribute("data-place")
      |> List.first()
    end

    defp rejoin(conn, place, path) do
      {:ok, view, _html} = conn |> put_connect_params(%{"place" => place}) |> live(path)
      view
    end

    test "keeps the messages a reader went back to", %{conn: conn, session: session} do
      seqs = for n <- 1..450, do: say(session, "Line #{n}").seq

      # The page as it is first sent has no place yet.
      refute conn |> get(~p"/history/1") |> html_response(200) =~ "data-place"
      {:ok, view, _html} = live(conn, ~p"/history/1")
      assert on_page(view) == Enum.take(seqs, -200)

      view |> element("#history-earlier") |> render_click()
      assert on_page(view) == Enum.take(seqs, -400)
      place = place(view)
      assert place == "history:#{session.id}:#{Enum.at(seqs, 50)}:end"

      again = rejoin(conn, place, ~p"/history/1")
      assert on_page(again) == Enum.take(seqs, -400)
      assert has_element?(again, "#history-earlier")
      refute has_element?(again, "#history-later")
      assert place(again) == place

      # It still follows the conversation.
      new = say(session, "Said after the page came back").seq
      assert List.last(on_page(again)) == new
    end

    test "keeps an earlier window, with the later messages a button away", %{
      conn: conn,
      session: session
    } do
      seqs = for n <- 1..450, do: say(session, "Line #{n}").seq
      first = hd(seqs)

      # A page that had gone back to the start holds the first 400.
      again = rejoin(conn, "history:#{session.id}:#{first}", ~p"/history/1")
      assert on_page(again) == Enum.take(seqs, 400)
      refute has_element?(again, "#history-earlier")

      again |> element("#history-later") |> render_click()
      assert List.last(on_page(again)) == List.last(seqs)

      # A place a search hit was left for wins over the hit.
      middle = Enum.at(seqs, 300)
      again = rejoin(conn, "history:#{session.id}:#{first}", ~p"/history/1?at=#{middle}")
      assert on_page(again) == Enum.take(seqs, 400)
      assert has_element?(again, "#messages-#{middle}[data-target='true']")

      # The place is for the page as it joins. A message the reader goes
      # to afterwards is opened round as ever.
      late = Enum.at(seqs, 420)
      render_patch(again, ~p"/history/1?at=#{late}")
      assert on_page(again) == Enum.slice(seqs, 321, 129)
    end

    test "a page that held the end comes back to the end", %{conn: conn, session: session} do
      # Review of #299, point 2: what arrived while the page was away was
      # behind Later messages, where the page follows nothing.
      seqs = for n <- 1..450, do: say(session, "Line #{n}").seq
      {:ok, view, _html} = live(conn, ~p"/history/1")
      view |> element("#history-earlier") |> render_click()
      assert on_page(view) == Enum.take(seqs, -400)
      place = place(view)

      missed = for n <- 1..30, do: say(session, "Said while the page was away #{n}").seq
      all = seqs ++ missed

      # The oldest leave the page, as they do when the messages arrive on
      # a page that is connected.
      again = rejoin(conn, place, ~p"/history/1")
      assert on_page(again) == Enum.take(all, -400)
      assert has_element?(again, "#history-earlier")
      refute has_element?(again, "#history-later")
      assert place(again) == "history:#{session.id}:#{Enum.at(all, 80)}:end"

      new = say(session, "Said after the page came back").seq
      assert List.last(on_page(again)) == new

      # A page with room for them keeps its first message.
      {:ok, view, _html} = live(conn, ~p"/history/1")
      short = place(view)
      assert short == "history:#{session.id}:#{Enum.at(all, -199)}:end"
      more = for n <- 1..30, do: say(session, "And more #{n}").seq
      again = rejoin(conn, short, ~p"/history/1")
      assert on_page(again) == Enum.take(all ++ [new] ++ more, -230)

      # A page on an earlier window says nothing of the end, and stays.
      view |> element("#history-earlier") |> render_click()
      view |> element("#history-earlier") |> render_click()
      assert has_element?(view, "#history-later")
      assert place(view) == "history:#{session.id}:#{hd(seqs)}"
    end

    test "a reader who went back on a page that held the end keeps the first message", %{
      conn: conn,
      session: session
    } do
      # Second review of #299, point 2: the browser leaves `end` out of
      # the place for a reader who is not at the end of the page
      # (assets/js/place.js), so what arrived meanwhile pushes nothing off
      # the page.
      seqs = for n <- 1..450, do: say(session, "Line #{n}").seq
      {:ok, view, _html} = live(conn, ~p"/history/1")
      view |> element("#history-earlier") |> render_click()
      held = place(view)
      assert String.ends_with?(held, ":end")

      for n <- 1..30, do: say(session, "Said while the page was away #{n}")

      again = rejoin(conn, String.replace_suffix(held, ":end", ""), ~p"/history/1")
      assert on_page(again) == Enum.take(seqs, -400)
      assert has_element?(again, "#history-later")
    end

    test "takes no place from another conversation, another page or a made-up value", %{
      conn: conn,
      session: session
    } do
      for n <- 1..250, do: say(session, "Line #{n}")
      new = reset()
      seqs = for n <- 1..250, do: say(new, "Later line #{n}").seq

      for place <- [
            "history:#{session.id}:#{hd(seqs)}",
            "dashboard:#{new.id}:#{hd(seqs)}",
            "history:#{new.id}:#{hd(seqs)}; drop",
            "history:#{new.id}:0",
            "history:#{new.id}:#{List.last(seqs) + 1000}",
            # Review of #299, point 1: a number SQLite cannot hold.
            "history:#{new.id}:9223372036854775808",
            "history:#{new.id}:99999999999999999999999999",
            hd(seqs),
            %{"history" => hd(seqs)}
          ] do
        assert on_page(rejoin(conn, place, ~p"/history/2")) == Enum.take(seqs, -200)
      end
    end
  end

  @tag :logged_out
  test "needs a logged-in browser", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/login"}}} = live(conn, ~p"/history/1")
  end

  test "an unknown conversation goes to the list, over the dashboard", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/?history=1"}}} = live(conn, ~p"/history/99")
    assert {:error, {:live_redirect, %{to: "/?history=1"}}} = live(conn, ~p"/history/nope")
  end

  defp subscribers do
    for {pid, _value} <- Registry.lookup(Joseph.PubSub, "sessions"), do: pid
  end
end
