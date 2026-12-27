defmodule JosephWeb.DashboardNeedsTest do
  # The "Needs you" group at the top of the task list: its rows, what a
  # tap or a reply in a row does on this page and on another, and the
  # yellow number.
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Needs
  alias Joseph.Reactions
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias Joseph.Tasks

  @options [%{"emoji" => "📦", "label" => "32 MB for both"}, %{"emoji" => "📎", "label" => "20 MB"}]

  setup do
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{session: Sessions.get_session(session.id)}
  end

  defp ask(session, text, title, about \\ []) do
    {:ok, event} = Tasks.notify_user(session, text, about, @options, nil, %{title: title})
    event.seq
  end

  # The DOM id of the row whose title is `title`.
  defp row(title), do: "#need-" <> Enum.find(Needs.list(), &(&1.title == title)).id

  # What the user sent to `session`.
  defp inputs(session) do
    for %{type: "input_queued", sender: "user"} = event <- Sessions.list_events(session.id),
        do: event
  end

  test "the group is absent while nothing waits, and a question brings it, live", %{
    conn: conn,
    session: session
  } do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#tasks-scroll > #needs[phx-hook=TaskMotion][data-motion=off]")
    refute has_element?(view, "#needs-heading")
    refute has_element?(view, "#tasks-attention")

    seq = ask(session, "Two limits differ. **Which** should stay?", "Which upload limit?")
    row = row("Which upload limit?")

    assert has_element?(view, "#needs[data-motion=on] #needs-heading #needs-count", "1")
    assert has_element?(view, "#tasks-open #tasks-attention", "1")
    assert has_element?(view, "#tasks-open[aria-label='Tasks, 1 needs you']")

    # The only row is unfolded: the whole message, the same buttons as
    # the message has, Reply and the way to the message.
    assert has_element?(view, "#{row}[data-need=question][data-state=open]")
    assert has_element?(view, "#{row}-toggle[aria-expanded=true] #{row}-title", "Which upload")
    assert has_element?(view, "#{row}-text strong", "Which")
    assert has_element?(view, "#{row}-reactions-0[phx-value-session='#{session.id}']", "32 MB")
    assert has_element?(view, "button#{row}-reply", "Reply")

    assert has_element?(
             view,
             ~s|a#{row}-show[href="#messages-#{seq}"][data-reply-to="messages-#{seq}"][data-reply-list=messages]|,
             "Show in conversation"
           )
  end

  test "with more than three rows none is unfolded, and a row and the group fold", %{
    conn: conn,
    session: session
  } do
    for n <- 1..4, do: ask(session, "Question #{n}?", "Title #{n}")
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#needs-count", "4")
    refute has_element?(view, "#needs [data-state=open]")

    # Newest first.
    assert render(view) =~ ~r/Title 4.*Title 3.*Title 2.*Title 1/s

    row = row("Title 2")
    view |> element("#{row}-toggle") |> render_click()
    assert has_element?(view, "#{row}[data-state=open] #{row}-text", "Question 2?")
    view |> element("#{row}-toggle") |> render_click()
    assert has_element?(view, "#{row}[data-state=closed]")

    view |> element("#needs-toggle") |> render_click()
    assert has_element?(view, "#needs-toggle[aria-expanded=false]")
    refute has_element?(view, "#needs [data-need]")
    assert has_element?(view, "#tasks-attention", "4")
  end

  test "a tap in the row answers the message too, once, and other pages drop the row", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    {:ok, view, _html} = live(conn, ~p"/")
    {:ok, other, _html} = live(conn, ~p"/")

    view |> element("#{row}-reactions-0") |> render_click()

    # Here the row stays, ticked, with the chosen button filled.
    assert has_element?(view, "#{row}[data-state=settled] #{row}-settled", "32 MB for both")
    assert has_element?(view, "#{row}-reactions-0[data-state=chosen][disabled]")
    refute has_element?(view, "#{row}-toggle")
    refute has_element?(view, "#needs-count", "1")
    refute has_element?(view, "#tasks-attention")
    # The message in the conversation shows the same answer.
    assert has_element?(view, "#messages-#{seq}-reactions-0[data-state=chosen]")

    refute has_element?(other, row)
    refute has_element?(other, "#needs-heading")
    assert has_element?(other, "#messages-#{seq}-reactions-0[data-state=chosen]")

    assert [%{payload: %{"reaction" => %{"emoji" => "📦"}}}] = inputs(session)

    # The ticked row goes when the phone's panel is closed.
    view |> element("#tasks-close") |> render_click()
    refute has_element?(view, row)
  end

  test "Reply in a row makes the next message a reply to it, which settles it", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#{row}-reply") |> render_click()
    assert has_element?(view, "#message-reply-text", "Replying to: Which should stay?")

    view |> form("#message-form", message: %{body: "Neither: 64 MB"}) |> render_submit()

    assert [%{payload: %{"reply_to" => %{"message" => ^seq}}}] = inputs(session)
    assert has_element?(view, "#{row}[data-state=settled] #{row}-settled", "Neither: 64 MB")
    assert has_element?(view, "#{row}-settled", "replied at")
  end

  test "a question of a conversation that has ended is still answered from its row", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    {:ok, next} = Coordinator.restart()
    :ok = Sessions.signal(next.id, "ready")
    row = row("Which upload limit?")
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             ~s|a#{row}-show[href="/history/#{session.conversation}?at=#{seq}"]:not([data-reply-to])|,
             "Show in history"
           )

    view |> element("#{row}-reactions-1") |> render_click()

    assert [%{seq: answer, payload: %{"text" => "📎 20 MB", "reply_to" => reply}}] = inputs(next)
    assert %{"session" => session.id, "message" => seq} == Map.take(reply, ["session", "message"])
    assert has_element?(view, "#{row}[data-state=settled] #{row}-reactions-1[data-state=chosen]")
    refute has_element?(view, "#tasks-attention")

    # The answer is a message of the conversation in use, whose quote
    # leads to the question in the history.
    assert has_element?(view, "#messages-#{answer}", "📎 20 MB")

    assert has_element?(
             view,
             ~s|a#messages-#{answer}-reply-to[href="/history/#{session.conversation}?at=#{seq}"]:not([data-reply-to])|
           )
  end

  test "a task that waits is a row with what it asked, and permission requests count", %{
    conn: conn,
    session: session
  } do
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "upload-limits"})
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#needs-heading")

    {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Which **branch**?")
    row = "#need-t-#{task.id}"

    assert has_element?(
             view,
             "#{row}[data-need=task][data-state=open] #{row}-title",
             "upload-limits"
           )

    assert has_element?(view, "#{row}-text strong", "branch")
    assert has_element?(view, ~s|a#{row}-task[href="/sessions/#{task.id}"]|, "Open task")
    refute has_element?(view, "#{row}-reply")
    assert has_element?(view, "#tasks-attention", "1")

    asking =
      Task.async(fn ->
        Sessions.request_permission(task.id, %{tool_name: "Bash", tool_input: %{command: "ls"}})
      end)

    assert eventually(fn -> has_element?(view, "#tasks-attention", "2") end)
    assert has_element?(view, "#needs-count", "1")
    Task.shutdown(asking, :brutal_kill)
  end

  # Review of PR #273. Each test says which finding it is for, and fails
  # without that finding's fix.

  # Finding 9.
  test "a question that comes while a row is open neither folds it nor opens itself", %{
    conn: conn,
    session: session
  } do
    ask(session, "Delete the old backups?", "Backups")
    first = row("Backups")
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#{first}[data-state=open]")

    ask(session, "Merge the pull request?", "Merge")
    second = row("Merge")

    assert has_element?(view, "#{first}[data-state=open]")
    assert has_element?(view, "#{second}[data-state=closed]")
    assert has_element?(view, "#needs-count", "2")

    # A page opened now chooses afresh: the newest of the two.
    {:ok, other, _html} = live(conn, ~p"/")
    assert has_element?(other, "#{second}[data-state=open]")
    assert has_element?(other, "#{first}[data-state=closed]")
  end

  # Finding 14.
  test "a tap in the row moves the focus to the row, which can take it", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    "#" <> id = row
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#{row}-reactions-0") |> render_click()

    assert_push_event(view, "needs:focus", %{id: ^id, part: "answer"})
    assert has_element?(view, "#{row}-answer[tabindex='-1']")

    # A tap on the message's own button leaves the focus where it is.
    again = ask(session, "And the timeout?", "Which timeout?")
    assert again != seq
    view |> element("#messages-#{again}-reactions-0") |> render_click()
    refute_push_event(view, "needs:focus", %{}, 50)
  end

  # Finding 5: the buttons of a question that was settled without one of
  # them are grey and cannot be pressed, on every page, at once.
  test "the message of a question that was replied to or withdrawn has grey buttons", %{
    conn: conn,
    session: session
  } do
    replied = ask(session, "Which should stay?", "Which upload limit?")
    withdrawn = ask(session, "Merge the pull request?", "Merge")
    {:ok, view, _html} = live(conn, ~p"/")
    {:ok, other, _html} = live(conn, ~p"/")

    assert has_element?(other, "#messages-#{replied}-reactions-0:not([disabled])")
    refute has_element?(other, "#messages-#{replied}-closed")

    view |> element("#messages-#{replied}-reply") |> render_click()
    view |> form("#message-form", message: %{body: "Neither: 64 MB"}) |> render_submit()

    {:ok, _} =
      Tasks.notify_user(session, "No need to merge.", nil, nil, nil, %{replaces: withdrawn})

    for page <- [view, other] do
      assert has_element?(page, "#messages-#{replied}-reactions-0[data-state=off][disabled]")
      assert has_element?(page, "#messages-#{replied}-reactions-1[data-state=off][disabled]")
      assert has_element?(page, "#messages-#{replied}-closed", "Answered with a reply")
      assert has_element?(page, "#messages-#{withdrawn}-reactions-0[data-state=off][disabled]")
      assert has_element?(page, "#messages-#{withdrawn}-closed", "Withdrawn by Joseph")
    end

    # A page opened afterwards draws them the same.
    {:ok, late, _html} = live(conn, ~p"/")
    assert has_element?(late, "#messages-#{replied}-reactions-0[data-state=off][disabled]")
    assert has_element?(late, "#messages-#{withdrawn}-closed", "Withdrawn by Joseph")
  end

  # Finding 1: the question is back on every page, and can be pressed.
  test "an answer the user cancels brings the row and the buttons back", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    :ok = Sessions.signal(session.id, "turn_started")
    {:ok, view, _html} = live(conn, ~p"/")

    {:ok, input} = Reactions.choose(session, seq, "📦")
    refute has_element?(view, row)
    assert has_element?(view, "#messages-#{seq}-reactions-0[data-state=chosen]")

    {:ok, _} = Sessions.cancel_input(session.id, input.seq, %{sender: "user"})

    assert has_element?(view, "#{row}[data-need=question]")
    assert has_element?(view, "#needs-count", "1")

    assert has_element?(
             view,
             "#messages-#{seq}-reactions-0:not([disabled]):not([data-state=chosen])"
           )
  end

  # Finding 7.
  test "a reply begun before the conversation is reset still goes with its question", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#{row("Which upload limit?")}-reply") |> render_click()

    {:ok, next} = Coordinator.restart()
    :ok = Sessions.signal(next.id, "ready")

    assert has_element?(view, "#message-reply-text", "Replying to: Which should stay?")
    view |> form("#message-form", message: %{body: "Neither: 64 MB"}) |> render_submit()

    assert [%{payload: %{"body" => body, "reply_to" => reply}}] = inputs(next)
    assert %{"session" => session.id, "message" => seq} == Map.take(reply, ["session", "message"])
    assert body =~ ~s(conversation="earlier">Which should stay? Choices offered: )
    assert String.ends_with?(body, "Neither: 64 MB")
    assert %{settled: %{settled_how: "replied"}} = Needs.get(session.id, seq)
  end

  # Finding 7: a reply to a message that is no open question has nothing
  # the new conversation could be given, so it becomes a message.
  test "a reply to a plain message is dropped as a reply when the conversation is reset", %{
    conn: conn,
    session: session
  } do
    {:ok, said} = Tasks.notify_user(session, "The limits are tidy now.")
    {:ok, view, _html} = live(conn, ~p"/")
    render_hook(view, "reply", %{"seq" => said.seq})
    assert has_element?(view, "#message-reply-text")

    {:ok, next} = Coordinator.restart()
    :ok = Sessions.signal(next.id, "ready")

    refute has_element?(view, "#message-reply-text")
  end

  # Finding 8.
  test "a reply to a question that was settled elsewhere is kept in the box", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    {:ok, next} = Coordinator.restart()
    :ok = Sessions.signal(next.id, "ready")
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#{row("Which upload limit?")}-reply") |> render_click()

    # Another device answers with a button meanwhile.
    {:ok, _} = Reactions.choose(Sessions.get_session(session.id), seq, "📦")
    [answer] = inputs(next)

    html =
      view |> form("#message-form", message: %{body: "A long, careful answer"}) |> render_submit()

    # Nothing was sent, the box was not cleared, and the page says why in
    # plain words.
    assert inputs(next) == [answer]
    refute_push_event(view, "composer:clear", %{}, 50)
    assert html =~ "Not sent: the message you were replying to has been answered"
    assert html =~ "Your text is still in the box"
    refute html =~ "question_settled"
    refute has_element?(view, "#message-reply-text")

    # Sent again, it is a message of its own.
    view |> form("#message-form", message: %{body: "A long, careful answer"}) |> render_submit()
    assert [^answer, %{payload: %{"body" => "A long, careful answer"} = payload}] = inputs(next)
    refute Map.has_key?(payload, "reply_to")
    assert_push_event(view, "composer:clear", %{})
  end

  # Findings 11 and 13: every event that marks a task as needing a look
  # brings its row, with what is wrong as the reason.
  test "a task that is marked as needing a look becomes a row at once", %{
    conn: conn,
    session: session
  } do
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "upload-limits"})
    :ok = Sessions.signal(task.id, "turn_started")
    {:ok, view, _html} = live(conn, ~p"/")
    row = "#need-t-#{task.id}"

    marks = [
      {"message_waiting", "input_waiting", "cannot take a message"},
      {"message_unconfirmed", "input_unconfirmed", "did a message arrive?"},
      {"stalled", "stalled", "running, gone quiet"}
    ]

    for {attention, type, label} <- marks do
      mark(task, nil)
      send(view.pid, {:session_event, event(task, "input_delivered")})
      refute has_element?(view, row), "the row stayed after #{type} was cleared"
      refute has_element?(view, "#tasks-attention")

      mark(task, attention)
      send(view.pid, {:session_event, event(task, type)})

      assert has_element?(view, "#{row}[data-need=task]"), "no row for #{type}"
      assert has_element?(view, "#{row}-toggle", label)
      assert has_element?(view, "#tasks-attention", "1")
    end
  end

  # Finding 15.
  test "a task that waits only for a permission request counts once, as its card", %{
    conn: conn,
    session: session
  } do
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "upload-limits"})
    :ok = Sessions.signal(task.id, "turn_started")
    {:ok, view, _html} = live(conn, ~p"/")

    asking =
      Task.async(fn ->
        Sessions.request_permission(task.id, %{tool_name: "Bash", tool_input: %{command: "ls"}})
      end)

    assert eventually(fn -> has_element?(view, "#tasks-attention", "1") end)
    assert Sessions.get_session(task.id).status == "waiting_input"
    refute has_element?(view, "#need-t-#{task.id}")
    refute has_element?(view, "#needs-heading")
    Task.shutdown(asking, :brutal_kill)
  end

  # Finding 13: an answered row goes when the group is folded.
  test "an answered row goes when the group is folded", %{conn: conn, session: session} do
    ask(session, "Which should stay?", "Which upload limit?")
    ask(session, "Merge the pull request?", "Merge")
    row = row("Which upload limit?")
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#{row}-toggle") |> render_click()
    view |> element("#{row}-reactions-0") |> render_click()
    assert has_element?(view, "#{row}[data-state=settled]")

    view |> element("#needs-toggle") |> render_click()
    view |> element("#needs-toggle") |> render_click()

    refute has_element?(view, row)
    assert has_element?(view, row("Merge"))
  end

  defp mark(task, attention) do
    task.id
    |> Sessions.get_session()
    |> Ecto.Changeset.change(attention: attention)
    |> Repo.update!()
  end

  defp event(task, type) do
    %Event{
      session_id: task.id,
      seq: 1,
      type: type,
      payload: %{"input_seq" => 1},
      inserted_at: DateTime.utc_now()
    }
  end

  defp eventually(fun, attempts \\ 250) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(10) && eventually(fun, attempts - 1)
    end
  end

  test "Later is a folded line outside the count, and Now brings a row back", %{
    conn: conn,
    session: session
  } do
    later = %{later: %{"when" => "you have headphones"}, title: "Listen to the import"}
    {:ok, _} = Tasks.notify_user(session, "Listen to it.", [], @options, nil, later)
    optional = %{default: "It stays blue.", title: "Which blue?"}
    {:ok, _} = Tasks.notify_user(session, "Which blue?", [], @options, nil, optional)
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#needs-later-toggle[aria-expanded=false] #needs-later-count", "2")
    assert has_element?(view, "#needs-later-toggle time#needs-later-next")
    refute has_element?(view, "#needs-heading")
    refute has_element?(view, "#tasks-attention")
    refute has_element?(view, "#needs [data-need]")

    view |> element("#needs-later-toggle") |> render_click()
    listen = row("Listen to the import")
    blue = row("Which blue?")

    # The button names the rows it unfolds, and not the whole group.
    assert has_element?(view, "#needs-later-toggle[aria-expanded=true]")
    ids = [listen, blue] |> Enum.map(&String.trim_leading(&1, "#")) |> Enum.sort()
    toggle = view |> element("#needs-later-toggle") |> render() |> LazyHTML.from_fragment()
    assert [controls] = LazyHTML.attribute(toggle, "aria-controls")
    assert Enum.sort(String.split(controls)) == ids
    refute has_element?(view, "#{listen}-age")
    assert has_element?(view, "#{blue}-until", "then It stays blue.")
    assert has_element?(view, "#{blue}-until", "optional: lapses")
    refute has_element?(view, "#{blue}-now")

    # A row in Later unfolds and is answered as any other.
    view |> element("#{blue}-toggle") |> render_click()
    assert has_element?(view, "#{blue}[data-state=open] #{blue}-reactions-0", "32 MB")

    view
    |> element("button#{listen}-now[aria-label='Now: bring back Listen to the import']")
    |> render_click()

    assert has_element?(view, "#needs-heading #needs-count", "1")
    assert has_element?(view, "#tasks-open #tasks-attention", "1")
    assert has_element?(view, "#needs-later-count", "1")
    assert has_element?(view, "#{listen}-age")
    refute has_element?(view, "#{listen}-now")

    # Finding 9 of the review of PR #275: the row takes the focus that its
    # Now button lost by going, and the move is read out.
    assert_push_event(view, "needs:focus", %{id: id, part: "toggle"})
    assert "#" <> id == listen
    assert has_element?(view, "#{listen}-toggle")

    assert has_element?(
             view,
             "#tasks-action-status",
             "Listen to the import is back in Needs you."
           )

    assert has_element?(view, "#needs-toggle[aria-controls='#{id}']")
    refute has_element?(view, "[aria-controls=needs]")
  end

  # Finding 9: a folded group has no row to take the focus.
  test "Now on a row gives the focus to the heading of a folded group", %{
    conn: conn,
    session: session
  } do
    {:ok, _} = Tasks.notify_user(session, "Which limit?", [], @options, nil, %{})
    later = %{later: %{"when" => "you have headphones"}, title: "Listen to the import"}
    {:ok, _} = Tasks.notify_user(session, "Listen to it.", [], @options, nil, later)
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#needs-toggle") |> render_click()
    refute has_element?(view, "#needs-toggle[aria-controls]")
    view |> element("#needs-later-toggle") |> render_click()
    view |> element("#{row("Listen to the import")}-now") |> render_click()

    assert_push_event(view, "needs:focus", %{id: "needs", part: "toggle"})
    assert has_element?(view, "#needs-toggle #needs-count", "2")
  end

  # Finding 8 of the review of PR #275.
  test "a row in Later shows everything that brings it back", %{conn: conn, session: session} do
    {:ok, task} = Tasks.start_task(session, %{brief: "Import the songs", name: "song-import"})
    at = DateTime.utc_now() |> DateTime.add(3, :day) |> Calendar.strftime("%Y-%m-%dT09:00")
    later = %{"when" => "you are home", "task" => task.id, "at" => at}
    asked = %{later: later, title: "Listen to the import"}
    {:ok, _} = Tasks.notify_user(session, "Listen to it.", [], @options, nil, asked)
    asked = %{later: %{"at" => at}, title: "Renew the licence"}
    {:ok, _} = Tasks.notify_user(session, "Renew it.", [], @options, nil, asked)
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#needs-later-toggle") |> render_click()

    listen = row("Listen to the import")

    words =
      view
      |> element("#{listen}-until")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()

    assert words =~ ~r/when you are home or the task song-import finishes\s+or\s+09:00 UTC/
    refute words =~ "comes back"
    assert has_element?(view, "#{listen}-until time#{listen}-until-at")

    renew = row("Renew the licence")
    assert has_element?(view, "#{renew}-until .sr-only", "comes back")
    assert has_element?(view, "#{renew}-until time#{renew}-until-at")
    refute has_element?(view, "#{renew}-until", "when")
  end

  test "a question that lapsed says so in the conversation, with its buttons off", %{
    conn: conn,
    session: session
  } do
    optional = %{default: "It stays blue.", title: "Which blue?"}
    {:ok, %{seq: seq}} = Tasks.notify_user(session, "Which blue?", [], @options, nil, optional)
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#messages-#{seq}-reactions-0:not([disabled])")
    refute has_element?(view, "#messages-#{seq}-closed")

    Needs.check(DateTime.add(DateTime.utc_now(), 8, :day), fn _note, _opts -> :ok end)

    assert has_element?(view, "#messages-#{seq}-reactions-0[disabled][data-state=off]")
    assert has_element?(view, "#messages-#{seq}-closed", "then It stays blue.")
    assert has_element?(view, "#messages-#{seq}-closed time#messages-#{seq}-closed-at")
    refute has_element?(view, "#needs-later-heading")

    # A page opened afterwards, and the reader of old conversations, show the same.
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#messages-#{seq}-closed", "Lapsed")
  end

  test "pull requests are rows, more than two share one, and a draft waits under Later", %{
    conn: conn,
    session: session
  } do
    urls = for number <- 1..4, do: "https://github.com/example/songs/pull/#{number}"

    for {url, number} <- Enum.with_index(urls, 1) do
      {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "import-#{number}"})
      {:ok, _} = Sessions.set_pr_url(task.id, url)
      {:ok, _} = Tasks.cancel_task(session, task.id)
    end

    github = fn states ->
      answers = Map.new(Enum.zip(urls, states))
      Needs.pull_requests(DateTime.utc_now(), [], &answers[&1])
    end

    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#needs-heading")

    github.([{:open, "passed"}, {:open, "failed"}, {:open, "draft"}, :unknown])
    one = row("import-1")
    [first | _] = urls

    assert has_element?(view, "#needs-count", "2")
    assert has_element?(view, "#tasks-open #tasks-attention", "2")
    assert has_element?(view, "#{one}[data-need=pull_request] #{one}-title", "import-1")
    assert has_element?(view, one, "Pull request #1, checks passed")
    view |> element("#{one}-toggle") |> render_click()
    assert has_element?(view, "#{one}-link[href='#{first}'][target=_blank]")
    assert has_element?(view, "a#{one}-task", "Open task")

    # The draft has no date, so the Later line names no next time.
    assert has_element?(view, "#needs-later-count", "1")
    refute has_element?(view, "#needs-later-next")
    view |> element("#needs-later-toggle") |> render_click()
    draft = row("import-3")
    assert has_element?(view, "#{draft}-until", "when it is no longer a draft")
    refute has_element?(view, "#{draft}-now")

    github.([{:open, "passed"}, {:open, "failed"}, {:open, "draft"}, {:open, "passed"}])
    assert has_element?(view, "#needs-count", "3")
    assert has_element?(view, "#need-p-all[data-need=pull_requests] #need-p-all-title", "3 pull")
    assert has_element?(view, "#need-p-all", "2 checks passed, 1 checks failed")
    refute has_element?(view, one)
    view |> element("#need-p-all-toggle") |> render_click()
    assert has_element?(view, "#need-p-all-pulls #{one}-link[href='#{first}']")
    assert has_element?(view, "#need-p-all-pulls a#{one}-task", "Open task")

    github.([:merged, :closed, :merged, :merged])
    refute has_element?(view, "#needs-heading")
    refute has_element?(view, "#tasks-attention")
  end
end
