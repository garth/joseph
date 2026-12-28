defmodule JosephWeb.DashboardNeedsTest do
  # The "Needs you" group at the top of the task list: its rows, what a
  # tap or a reply in a row does on this page and on another, and the
  # yellow number.
  use JosephWeb.ConnCase

  import Ecto.Query, only: [from: 2]

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Needs
  alias Joseph.Reactions
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias Joseph.Tasks

  @head String.duplicate("a1b2c3d4", 5)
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
    assert has_element?(view, "button#{row}-reply", "Use the message box")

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

  test "a tap in the row answers the message too, once, and every page drops the row", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    {:ok, view, _html} = live(conn, ~p"/")
    {:ok, other, _html} = live(conn, ~p"/")

    view |> element("#{row}-reactions-0") |> render_click()

    # The row goes, and the message in the conversation keeps the answer.
    for page <- [view, other] do
      refute has_element?(page, row)
      refute has_element?(page, "#needs-heading")
      refute has_element?(page, "#tasks-attention")
      assert has_element?(page, "#messages-#{seq}-reactions-0[data-state=chosen]")
    end

    # The page it was answered on reads out what became of it.
    status = "Answered “Which upload limit?”: 32 MB for both"
    assert has_element?(view, "#tasks-action-status[role=status]", status)
    refute has_element?(other, "#tasks-action-status", "Answered")

    assert [%{payload: %{"reaction" => %{"emoji" => "📦"}}}] = inputs(session)
  end

  test "answered questions never pile up in the list, and the open ones all stay", %{
    conn: conn,
    session: session
  } do
    titles = for n <- 1..6, do: "Title #{n}"
    seqs = for title <- titles, do: {title, ask(session, "About #{title}?", title)}
    later = %{later: %{"when" => "you have headphones"}, title: "Listen"}
    {:ok, _} = Tasks.notify_user(session, "Listen to it.", [], @options, nil, later)
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#needs-later-toggle") |> render_click()
    rows = Map.new(titles ++ ["Listen"], &{&1, row(&1)})

    # Two in their rows, one on its message, one with a reply, and one in
    # Later.
    for title <- ["Title 1", "Title 4"] do
      view |> element("#{rows[title]}-toggle") |> render_click()
      view |> element("#{rows[title]}-reactions-0") |> render_click()
    end

    {_, seq} = List.keyfind(seqs, "Title 2", 0)
    view |> element("#messages-#{seq}-reactions-1") |> render_click()
    view |> element("#{rows["Title 5"]}-toggle") |> render_click()
    view |> element("#{rows["Title 5"]}-reply") |> render_click()
    view |> form("#message-form", message: %{body: "Neither"}) |> render_submit()
    view |> element("#{rows["Listen"]}-toggle") |> render_click()
    view |> element("#{rows["Listen"]}-reactions-0") |> render_click()

    for title <- ["Title 1", "Title 2", "Title 4", "Title 5", "Listen"],
        do: refute(has_element?(view, rows[title]), "#{title} is still in the list")

    for title <- ["Title 3", "Title 6"],
        do: assert(has_element?(view, "#{rows[title]}[data-state=closed]"))

    assert has_element?(view, "#needs-count", "2")
    assert has_element?(view, "#tasks-attention", "2")
    refute has_element?(view, "#needs-later-heading")
  end

  # The next row moves up under the finger as the answered one goes, and
  # `tap_guard.js` keeps a tap from answering it (task_motion_dom.test.mjs).
  # What reaches the server was meant: it is never dropped.
  test "the page asks for the tap guard, and answers in a row are all taken", %{
    conn: conn,
    session: session
  } do
    ask(session, "Merge the pull request?", "Merge")
    ask(session, "Which should stay?", "Which upload limit?")
    {first, second} = {row("Which upload limit?"), row("Merge")}
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#needs[data-guard-taps] #{first}-reactions-0[phx-click=react]")

    view |> element("#{second}-toggle") |> render_click()
    view |> element("#{first}-reactions-0") |> render_click()
    view |> element("#{second}-reactions-0") |> render_click()

    assert [_, _] = inputs(session)
    refute has_element?(view, second)
  end

  # An emoji without a label is all there is to read out, also when the
  # answer goes to a later conversation as a reply.
  test "the answer read out names an emoji that has no label", %{conn: conn, session: session} do
    plain = [%{"emoji" => "👍"}, %{"emoji" => "👎"}]
    title = %{title: "Merge"}
    {:ok, %{seq: seq}} = Tasks.notify_user(session, "Merge it?", [], plain, nil, title)
    {:ok, next} = Coordinator.restart()
    :ok = Sessions.signal(next.id, "ready")
    row = row("Merge")
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#{row}-reactions-0") |> render_click()

    assert %{settled: %{answer: "👍", chosen: "👍"}} = Needs.get(session.id, seq)
    assert has_element?(view, "#tasks-action-status", "Answered “Merge”: 👍")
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
    refute has_element?(view, row)
    refute has_element?(view, "#tasks-attention")
    assert has_element?(view, "#messages-#{seq}-closed", "Answered with a reply")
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
    refute has_element?(view, row)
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

  # Finding 14: the focus of a row that goes is kept by `keep_focus.js`,
  # which is tested in a browser (task_motion_dom.test.mjs). These are the
  # elements it is told to use.
  test "the group names what takes the focus when its last row goes", %{
    conn: conn,
    session: session
  } do
    ask(session, "Which should stay?", "Which upload limit?")
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, ~s|#needs[data-keep-focus="tasks-heading tasks-search-input"]|)
    assert has_element?(view, "#tasks-heading[tabindex='-1']")
    assert has_element?(view, "input#tasks-search-input")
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

    # Finding 9 of the review of PR #275: the move is read out, and the row
    # keeps the focus its Now button lost by going (`keep_focus.js`).
    assert has_element?(view, "#{listen}-toggle")

    assert has_element?(
             view,
             "#tasks-action-status",
             "Listen to the import is back in Needs you."
           )

    assert has_element?(
             view,
             "#needs-toggle[aria-controls='#{String.trim_leading(listen, "#")}']"
           )

    refute has_element?(view, "[aria-controls=needs]")
  end

  test "Now on a row counts it in a group that is folded", %{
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

      Needs.pull_requests(DateTime.utc_now(), [], fn url ->
        with {:open, state} <- answers[url], do: {:open, state, @head}
      end)
    end

    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#needs-heading")

    github.([{:open, "passed"}, {:open, "failed"}, {:open, "draft"}, :unknown])
    one = row("import-1")
    [first | _] = urls

    assert has_element?(view, "#needs-count", "2")
    assert has_element?(view, "#tasks-open #tasks-attention", "2")
    assert has_element?(view, "#{one}[data-need=pull_request] #{one}-title", "import-1")
    assert has_element?(view, one, "example/songs #1, checks passed")
    view |> element("#{one}-toggle") |> render_click()
    assert has_element?(view, "#{one}-link[href='#{first}'][target=_blank]", "example/songs #1")
    assert has_element?(view, "#{one}-head[title='#{@head}']", "a1b2c3d")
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
    assert has_element?(view, "#need-p-all", "2 passed, 1 failed")
    refute has_element?(view, one)
    view |> element("#need-p-all-toggle") |> render_click()
    assert has_element?(view, "#need-p-all-pulls #{one}-link[href='#{first}']")
    assert has_element?(view, "#need-p-all-pulls a#{one}-task", "Open task")

    github.([:merged, :closed, :merged, :merged])
    refute has_element?(view, "#needs-heading")
    refute has_element?(view, "#tasks-attention")
  end

  # What is typed and pressed in a row.

  @key String.duplicate("ab", 16)

  defp named_task(session, name, attention \\ nil) do
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: name})
    :ok = Sessions.signal(task.id, "turn_started")
    if attention, do: mark(task, attention), else: Sessions.get_session(task.id)
  end

  # Sends `body` from the row's box, on the decision the form has now or
  # the one given, as the hook does.
  defp type(view, row, body, opts \\ []) do
    form = "#{row}-body form[phx-submit=need_reply]"
    drawn = view |> element(form) |> render() |> LazyHTML.from_fragment()
    [id] = LazyHTML.attribute(drawn, "id")
    [decision] = LazyHTML.attribute(drawn, "data-decision")

    view
    |> element(form)
    |> render_submit(%{
      "body" => body,
      "key" => opts[:key] || @key,
      "decision" => opts[:decision] || decision
    })

    id
  end

  # A press as a page that has not heard of a change would send it.
  defp press(view, row, action, decision) do
    render_hook(view, "need_action", %{
      "need" => String.trim_leading(row, "#need-"),
      "do" => action,
      "decision" => decision
    })
  end

  defp status(view), do: view |> element("#tasks-action-status") |> render()
  defp decision(row), do: Enum.find(Needs.list(), &("#need-" <> &1.id == row)).decision

  # Opens the page with the row folded out.
  defp open(conn, row) do
    {:ok, view, _html} = live(conn, ~p"/")

    unless has_element?(view, "#{row}[data-state=open]"),
      do: view |> element("#{row}-toggle") |> render_click()

    view
  end

  defp pulls(session, states) do
    urls =
      for {_state, number} <- Enum.with_index(states, 1) do
        url = "https://github.com/example/songs/pull/#{number}"
        {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "import-#{number}"})
        {:ok, _} = Sessions.set_pr_url(task.id, url)
        {:ok, _} = Tasks.cancel_task(session, task.id)
        url
      end

    says(urls, states)
    urls
  end

  # What GitHub says of `urls`: a state, or a state and a commit.
  defp says(urls, states) do
    answers = Map.new(Enum.zip(urls, states))

    Needs.pull_requests(DateTime.utc_now(), [], fn url ->
      case answers[url] do
        {state, head} -> {:open, state, head}
        state -> {:open, state, @head}
      end
    end)
  end

  test "a reply typed in a question's row answers its message, once", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    view = open(conn, row)
    decision = decision(row)

    assert has_element?(view, "#{row}-form label", "Reply in your own words")
    assert has_element?(view, "#{row}-form-send[aria-label='Send: Reply in your own words']")
    type(view, row, "   ")
    assert inputs(session) == []

    form = type(view, row, "Neither: 50 MB")
    assert_push_event(view, "needs:sent", %{form: ^form, key: @key})
    assert_push_event(view, "needs:forms", %{forms: []})
    assert [%{payload: payload}] = inputs(session)
    assert %{"text" => "Neither: 50 MB", "reply_to" => %{"message" => ^seq}} = payload
    refute has_element?(view, row)
    assert has_element?(view, "#tasks-action-status", "Sent to Joseph.")

    # A second one, sent before the page heard that the row had gone.
    render_hook(view, "need_reply", %{
      "need" => String.trim_leading(row, "#need-"),
      "body" => "Neither: 50 MB",
      "key" => @key,
      "decision" => decision
    })

    assert [_] = inputs(session)
    assert has_element?(view, "#tasks-action-status", "This was sent already.")
  end

  test "a reply to a question that was answered elsewhere is not sent and says so", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    view = open(conn, row)

    # The page has not heard of it yet.
    Repo.update_all(Joseph.Needs.Need,
      set: [settled_at: DateTime.utc_now(), settled_how: "answered"]
    )

    form = type(view, row, "Neither")
    assert inputs(session) == []
    refute_push_event(view, "needs:sent", %{form: ^form}, 50)
    assert has_element?(view, "#tasks-action-status", "Not sent: this has been answered")
    assert Needs.get(session.id, seq).settled
  end

  test "a reply that got no answer in time keeps its words, and the repeat is one reply", %{
    conn: conn,
    session: session
  } do
    ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    view = open(conn, row)
    decision = decision(row)
    pid = GenServer.whereis(Sessions.Server.via(session.id))
    :sys.get_state(pid)
    before = Application.get_env(:joseph, Sessions, [])
    on_exit(fn -> Application.put_env(:joseph, Sessions, before) end)
    Application.put_env(:joseph, Sessions, Keyword.put(before, :call_timeout, 100))
    :sys.suspend(pid)
    form = type(view, row, "Neither")
    :sys.resume(pid)
    :sys.get_state(pid)
    Application.put_env(:joseph, Sessions, before)

    # Joseph's session took it all the same, a moment later.
    refute_push_event(view, "needs:sent", %{form: ^form}, 50)
    assert has_element?(view, "#tasks-action-status", "the same words are taken once")
    assert [_] = inputs(session)

    render_hook(view, "need_reply", %{
      "need" => String.trim_leading(row, "#need-"),
      "body" => "Neither",
      "key" => @key,
      "decision" => decision
    })

    assert [_] = inputs(session)
  end

  test "a task's own question is answered in its row, and the answer goes to the task", %{
    conn: conn,
    session: session
  } do
    task = named_task(session, "upload-limits")
    {:ok, _} = Tasks.request_input(task, "Which branch?")
    :ok = Sessions.signal(task.id, "turn_ended")
    row = "#need-t-#{task.id}"
    view = open(conn, row)

    assert has_element?(view, "#{row}-form label", "Answer the task")
    refute has_element?(view, "#{row}-trouble")
    type(view, row, "main")

    assert [%{payload: %{"body" => "main"}}] = inputs(task)
    assert inputs(session) == []
    assert eventually(fn -> not has_element?(view, row) end)
    assert has_element?(view, "#tasks-action-status", "Sent to the task upload-limits.")
  end

  test "a task that stopped says why, takes a message, and carries on when asked", %{
    conn: conn,
    session: session
  } do
    task = named_task(session, "upload-limits")
    failed = %{"error" => "server_error", "last_assistant_message" => "API Error: overloaded"}
    :ok = Sessions.signal(task.id, "turn_failed", failed)

    row = "#need-t-#{task.id}"
    view = open(conn, row)
    assert has_element?(view, "#{row}-trouble", "turn ended in an error")
    assert has_element?(view, "#{row}-message[tabindex='0']", "overloaded")
    assert has_element?(view, "#{row}-form label", "Message the task")
    assert has_element?(view, "#{row}-carry-on[data-need-send]", "Ask it to carry on")
    refute has_element?(view, "#{row}-terminal")

    view |> element("#{row}-carry-on") |> render_click()
    assert [%{payload: %{"body" => "Please carry on from where you stopped."}}] = inputs(task)
    assert has_element?(view, "#tasks-action-status", "Asked the task upload-limits to carry on.")
  end

  test "a prompt in a terminal has a way straight to it and no box", %{
    conn: conn,
    session: session
  } do
    task = named_task(session, "upload-limits", "blocked")
    row = "#need-t-#{task.id}"
    view = open(conn, row)

    assert has_element?(
             view,
             ~s|a#{row}-terminal[href="/sessions/#{task.id}#terminal-#{task.id}"]|,
             "Go to its terminal"
           )

    assert has_element?(view, "#{row}-trouble", "only someone at its terminal can answer")
    refute has_element?(view, "#{row} textarea")

    mark(task, "stalled")
    send(view.pid, {:session_event, event(task, "stalled")})
    assert has_element?(view, "#{row}-terminal")
    assert has_element?(view, "#{row} textarea")
  end

  test "a message that may not have arrived is settled in the row", %{
    conn: conn,
    session: session
  } do
    Application.put_env(:joseph, :unconfirmed_grace, 0)
    on_exit(fn -> Application.delete_env(:joseph, :unconfirmed_grace) end)
    Joseph.Harness.Fake.observe()
    task = named_task(session, "upload-limits")
    Joseph.Harness.Fake.mid_turn(true)
    Joseph.Harness.Fake.unsure(true)
    {:ok, _} = Sessions.send_input(task.id, %{body: "Use main", sender: "user"})
    pid = GenServer.whereis(Sessions.Server.via(task.id))
    send(pid, :check_agent)
    :sys.get_state(pid)

    row = "#need-t-#{task.id}"
    view = open(conn, row)
    assert has_element?(view, "#{row} #unconfirmed-#{task.id}-body", "Use main")
    assert has_element?(view, "#{row} #send-again-#{task.id}")
    refute has_element?(view, "#{row} textarea")
    view |> element("#{row} #drop-#{task.id}") |> render_click()

    assert [%{state: "dropped"}] =
             for(i <- Sessions.list_inputs(task.id), i.body == "Use main", do: i)

    assert eventually(fn -> not has_element?(view, row) end)
  end

  test "a pull request's row sends Joseph the request, and merges nothing itself", %{
    conn: conn,
    session: session
  } do
    [url] = pulls(session, ["passed"])
    row = row("import-1")
    view = open(conn, row)
    assert has_element?(view, "#{row}-merge[data-need-send][phx-click=need_action]", "Merge it")
    assert has_element?(view, "#{row}-merge[aria-label^='Merge it: example/songs #1 at a1b2c3d']")
    refute has_element?(view, "#{row}-fix")

    decision = decision(row)
    view |> element("#{row}-merge") |> render_click()
    refute has_element?(view, row)
    refute has_element?(view, "#tasks-attention")
    assert has_element?(view, "#tasks-action-status", "Sent to Joseph. The row comes back")
    assert [%{payload: %{"body" => "Merge pull request " <> about}}] = inputs(session)
    assert about =~ url

    # A press from another device, for a row that has gone, does nothing.
    # With no row to say so under, a notice does.
    refute has_element?(view, "#flash-error")
    press(view, row, "merge", decision)
    assert [_] = inputs(session)
    refused = "Not sent: this was decided a moment ago, here or on another device."
    assert status(view) =~ refused
    assert has_element?(view, "#flash-error", refused)
  end

  # Second review, finding 6.
  test "words typed about a pull request are the decision about it", %{
    conn: conn,
    session: session
  } do
    [url] = pulls(session, ["passed"])
    row = row("import-1")
    view = open(conn, row)
    decision = decision(row)
    type(view, row, "Do not merge this.")
    assert [%{payload: %{"body" => "About pull request " <> about}}] = inputs(session)
    assert about =~ url and about =~ "\n\nDo not merge this."
    assert status(view) =~ "Sent to Joseph. The row comes back"
    refute has_element?(view, row)

    press(view, row, "merge", decision)
    assert [_] = inputs(session)
  end

  # Second review, finding 7: the page's list is older than the server's.
  test "all that passed are not merged when one more has passed since", %{
    conn: conn,
    session: session
  } do
    urls = pulls(session, ["passed", "passed", "failed"])
    view = open(conn, "#need-p-all")
    [decision] = drawn(view, "#need-p-all-merge", "phx-value-decision")

    # GitHub's answer is in the table, and the page has not been told.
    Repo.update_all(from(n in Needs.Need, where: n.title == ^List.last(urls)),
      set: [state: "passed"]
    )

    press(view, "#need-p-all", "merge", decision)
    assert inputs(session) == []
    assert status(view) =~ "New: example/songs #3."
  end

  # Second review, finding 5.
  test "a question that is open again takes no answer from an old page", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    view = open(conn, row)
    [old] = drawn(view, "#{row}-form", "data-decision")

    [button] =
      drawn(
        view,
        "#{row}-body button[phx-click=react][phx-value-emoji='📦']",
        "phx-value-decision"
      )

    assert button == old

    :ok = Sessions.signal(session.id, "turn_started")
    type(view, row, "Neither.")
    [answer] = inputs(session)
    refute has_element?(view, row)
    {:ok, _} = Sessions.cancel_input(session.id, answer.payload["input_seq"])
    assert has_element?(view, "#{row}-unsent-text", "Neither.")

    stale = %{"message" => "#{seq}", "session" => session.id, "emoji" => "📎"}
    render_hook(view, "react", Map.put(stale, "decision", old))
    assert [_] = inputs(session)
    type(view, row, "Both.", decision: old, key: String.duplicate("ef", 16))
    assert [_] = inputs(session)
    type(view, row, "Both.", key: String.duplicate("ef", 16))
    assert [_, %{payload: %{"text" => "Both."}}] = inputs(session)
  end

  test "a pull request whose checks failed can be mended, not merged", %{
    conn: conn,
    session: session
  } do
    pulls(session, ["failed"])
    row = row("import-1")
    view = open(conn, row)
    refute has_element?(view, "#{row}-merge")

    press(view, row, "merge", decision(row))
    assert inputs(session) == []
    assert has_element?(view, "#{row}-note", "Not sent")

    view |> element("#{row}-fix", "Have it fixed") |> render_click()

    assert [%{payload: %{"body" => "The checks failed. Have this fixed: " <> _}}] =
             inputs(session)

    refute has_element?(view, row)
  end

  test "the row of several pull requests merges one, or all that passed after a question", %{
    conn: conn,
    session: session
  } do
    pulls(session, ["passed", "passed", "failed", "passed"])
    view = open(conn, "#need-p-all")
    one = row("import-1")
    assert has_element?(view, "#need-p-all-merge[data-confirm*='3 pull requests']", "Merge the 3")
    assert has_element?(view, "#{row("import-3")}-fix")

    view |> element("#{one}-merge") |> render_click()
    refute has_element?(view, "#{one}-pull")
    assert has_element?(view, "#need-p-all-merge", "Merge the 2")

    view |> element("#need-p-all-merge") |> render_click()
    assert [_, %{payload: %{"body" => "Merge these 2 pull requests:" <> list}}] = inputs(session)
    assert list =~ "/pull/2 at commit #{@head}" and list =~ "/pull/4 at commit #{@head}"
    refute list =~ "/pull/1" or list =~ "/pull/3"
    assert [%{title: "import-3"}] = Needs.list()
  end

  # Review of PR #284, finding 2.
  test "the confirmation lists what it is about, and stands for nothing else", %{
    conn: conn,
    session: session
  } do
    urls = pulls(session, ["passed", "passed", "failed"])
    view = open(conn, "#need-p-all")
    merge = "#need-p-all-merge"

    [detail] = drawn(view, merge, "data-confirm-detail")
    [decision] = drawn(view, merge, "phx-value-decision")
    lines = String.split(detail, "\n")
    assert Enum.sort(lines) == ["example/songs #1 at a1b2c3d", "example/songs #2 at a1b2c3d"]

    # The third passes while the dialog is open.
    says(urls, ["passed", "passed", "passed"])
    assert has_element?(view, merge, "Merge the 3")
    press(view, "#need-p-all", "merge", decision)
    assert inputs(session) == []
    assert status(view) =~ "New: example/songs #3."
    assert has_element?(view, "#need-p-all-note", "Not sent")
    assert_push_event(view, "needs:noted", %{row: "need-p-all"})

    # Another commit comes to one that stays.
    says(urls, ["passed", {"passed", String.duplicate("f", 40)}, "failed"])
    press(view, "#need-p-all", "merge", decision)
    assert inputs(session) == []

    assert status(view) =~
             "example/songs #2 has new commits: it was at a1b2c3d and is now at fffffff."

    # What the list has now is sent.
    view |> element(merge) |> render_click()
    assert [%{payload: %{"body" => body}}] = inputs(session)
    assert body =~ "/pull/2 at commit #{String.duplicate("f", 40)}"
  end

  test "words typed about pull requests stay in the box when those change", %{
    conn: conn,
    session: session
  } do
    urls = pulls(session, ["passed", "passed", "passed"])
    row = "#need-p-all"
    view = open(conn, row)
    [decision] = drawn(view, "#{row}-form", "data-decision")
    says(urls, ["passed", "passed", {"passed", String.duplicate("f", 40)}])

    form = type(view, row, "All but the second.", decision: decision)
    assert inputs(session) == []
    refute_push_event(view, "needs:sent", %{form: ^form}, 50)
    [now] = drawn(view, "#{row}-form", "data-decision")
    assert now != decision

    # The words now belong to what the reader has just been told.
    assert_push_event(view, "needs:refused", %{form: ^form, key: @key, decision: ^now})
    assert status(view) =~ "Your words are still in the box."
    type(view, row, "All but the second.", decision: now)
    assert [%{payload: %{"body" => "About these 3 pull requests:" <> _}}] = inputs(session)
    assert_push_event(view, "needs:sent", %{form: ^form, key: @key})
  end

  # Finding 5.
  test "an answer to a task's question does not answer its next one", %{
    conn: conn,
    session: session
  } do
    task = named_task(session, "upload-limits")
    {:ok, _} = Tasks.request_input(task, "Which branch?")
    :ok = Sessions.signal(task.id, "turn_ended")
    row = "#need-t-#{task.id}"
    view = open(conn, row)
    [decision] = drawn(view, "#{row}-form", "data-decision")

    {:ok, _} = Sessions.send_input(task.id, %{body: "main", sender: "session/#{session.id}"})
    :ok = Sessions.signal(task.id, "turn_started")
    {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Delete the old one?")
    :ok = Sessions.signal(task.id, "turn_ended")

    form = type(view, row, "Yes, that one", decision: decision)
    assert inputs(task) == []
    assert status(view) =~ "Not sent: the task now asks something else."
    assert_push_event(view, "needs:refused", %{form: ^form})
    assert has_element?(view, row, "Delete the old one?")
    assert Sessions.get_session(task.id).status == "waiting_input"
  end

  # Finding 10: the page asks as it connects again.
  test "a task that did not act on a message says when it was sent", %{
    conn: conn,
    session: session
  } do
    task = named_task(session, "upload-limits")
    {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Which limit?")
    asked = Sessions.open_question(Sessions.get_session(task.id))
    row = "#need-t-#{task.id}"
    refute conn |> open(row) |> has_element?("#{row}-sent-before")

    Joseph.Repo.insert!(%Needs.Decision{
      subject: "task:#{task.id}",
      version: to_string(asked.seq),
      attempt: 0,
      action: "reply",
      session_id: task.id,
      input_seq: 1,
      inserted_at: DateTime.add(DateTime.utc_now(), -12, :minute),
      delivered_at: DateTime.add(DateTime.utc_now(), -11, :minute)
    })

    assert conn |> open(row) |> element("#{row}-sent-before") |> render() =~ "still waiting"
  end

  test "the page can ask which of its words were sent", %{conn: conn, session: session} do
    ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    view = open(conn, row)
    assert has_element?(view, "#needs-drafts[phx-hook=RowDrafts]")
    type(view, row, "Neither")

    other = String.duplicate("cd", 16)
    render_hook(view, "need_drafts", %{"keys" => [other, @key, "x", 7]})
    assert_reply(view, %{taken: [@key]})
    render_hook(view, "need_drafts", %{"keys" => "x"})
    assert_reply(view, %{taken: []})
  end

  # Second review, finding 8: the page dropped the words of a message that
  # never arrived.
  test "words whose message was cancelled are not among those sent", %{
    conn: conn,
    session: session
  } do
    ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    view = open(conn, row)
    :ok = Sessions.signal(session.id, "turn_started")
    type(view, row, "Neither")
    [answer] = inputs(session)
    render_hook(view, "need_drafts", %{"keys" => [@key]})
    assert_reply(view, %{taken: [@key]})

    {:ok, _} = Sessions.cancel_input(session.id, answer.payload["input_seq"])
    render_hook(view, "need_drafts", %{"keys" => [@key]})
    assert_reply(view, %{taken: []})

    # The same words with the same key are a message again.
    type(view, row, "Neither")
    assert [_, %{payload: %{"text" => "Neither"}}] = inputs(session)
    render_hook(view, "need_drafts", %{"keys" => [@key]})
    assert_reply(view, %{taken: [@key]})
  end

  defp drawn(view, selector, attribute) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute(attribute)
  end

  test "two tasks whose messages are paused are decided about in one row", %{
    conn: conn,
    session: session
  } do
    [x, y] =
      Enum.sort([named_task(session, "menu-names").id, named_task(session, "menu-layout").id])

    link =
      Repo.insert!(%Joseph.Messages.Link{
        a_id: x,
        b_id: y,
        purpose: "agree on the names",
        granted_by: session.id
      })

    now = DateTime.utc_now()

    chain =
      Repo.insert!(%Joseph.Messages.Chain{
        link_id: link.id,
        status: "paused",
        started_at: now,
        paused_at: now,
        paused_reason: "chain_hops",
        pauses: 1
      })

    row = "#need-c-c_#{chain.id}"
    view = open(conn, row)
    assert has_element?(view, "#needs-count", "1")
    assert has_element?(view, "#{row}-trouble", "agree on the names")
    assert has_element?(view, "a#{row}-chain-task-1")
    view |> element("#{row}-end", "End the exchange") |> render_click()
    assert [%{payload: %{"body" => body}}] = inputs(session)

    assert body ==
             "End the paused messages between tasks #{x} and #{y} (chain c_#{chain.id}, pause 1)."

    refute has_element?(view, row)
  end

  test "a permission request has a line in the list that goes to its card on a phone", %{
    conn: conn,
    session: session
  } do
    task = named_task(session, "upload-limits")

    asking =
      Task.async(fn ->
        Sessions.request_permission(task.id, %{tool_name: "Bash", tool_input: %{command: "ls"}})
      end)

    {:ok, view, _html} = live(conn, ~p"/")
    line = "#needs button[id^=need-card-permission-#{task.id}].lg\\:hidden"
    assert eventually(fn -> has_element?(view, line, "Asks for permission") end)
    # It allows nothing: the card shows what the call would send first.
    refute has_element?(view, "#{line}[phx-click*=allow]")
    assert has_element?(view, "[id^=permission-#{task.id}][tabindex='-1']")
    Task.shutdown(asking, :brutal_kill)
  end
end
