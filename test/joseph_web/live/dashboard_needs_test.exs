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

  @head String.duplicate("a1", 20)
  @other_head String.duplicate("b2", 20)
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

    assert has_element?(
             view,
             "button#{row}-reply[aria-label='Reply to Which upload limit?']",
             "Reply"
           )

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
    status = "Answered “Which upload limit?”: 📦 32 MB for both"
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
        do: refute(has_element?(view, "#{rows[title]}:not([data-answered])"), "#{title} is open")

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
    refute has_element?(view, "#{second}:not([data-answered])")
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
    assert has_element?(view, "#{row}[data-answered]")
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
    assert has_element?(view, "#{row}-reply[aria-label='Reply to upload-limits']")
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
    assert has_element?(view, "#{row}[data-answered] #{row}-answer", "📦 32 MB for both")
    refute has_element?(view, "#needs-count")
    assert has_element?(view, "#messages-#{seq}-reactions-0[data-state=chosen]")

    {:ok, _} = Sessions.cancel_input(session.id, input.seq, %{sender: "user"})

    assert has_element?(view, "#{row}[data-need=question]")
    assert has_element?(view, "#needs-count", "1")
    assert has_element?(view, "#{row}-doubt", "may or may not have arrived: 📦 32 MB for both")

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

  test "a tap on a message goes to its conversation, though a reset came before the tap", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    other = ask(session, "Which font?", "Which font?")
    {:ok, view, _html} = live(conn, ~p"/")
    # What the browser still shows, and sends.
    drawn = view |> element("#messages-#{seq}") |> render() |> LazyHTML.from_fragment()
    [value] = drawn |> LazyHTML.query("#messages-#{seq}-reactions-0") |> LazyHTML.attributes()
    tap = for {"phx-value-" <> name, value} <- value, into: %{}, do: {name, value}
    [click] = drawn |> LazyHTML.query("#messages-#{seq}-reply") |> LazyHTML.attribute("phx-click")
    ["push", %{"event" => "reply", "value" => reply}] = click |> Jason.decode!() |> hd()

    {:ok, next} = Coordinator.restart()
    :ok = Sessions.signal(next.id, "ready")
    # The new conversation has questions under the same numbers.
    for n <- 1..(other + 2), do: ask(next, "New #{n}?", "New #{n}")

    render_hook(view, "react", tap)
    assert %{settled: %{settled_how: "answered"}} = Needs.get(session.id, seq)
    render_hook(view, "reply", reply)
    assert has_element?(view, "#message-reply-text", "Which should stay?")
    assert [%{payload: %{"body" => body}}] = inputs(next)
    assert body =~ "Which should stay?"
    refute Enum.any?(Needs.list(), &(&1.session_id == next.id and &1.answer))
  end

  # The new conversation never saw the message, so it is given it whole.
  test "a reply to a plain message stays a reply when the conversation is reset", %{
    conn: conn,
    session: session
  } do
    {:ok, said} = Tasks.notify_user(session, "The limits are tidy now.")
    {:ok, view, _html} = live(conn, ~p"/")
    render_hook(view, "reply", %{"key" => "question:#{said.session_id}:#{said.seq}"})

    {:ok, next} = Coordinator.restart()
    :ok = Sessions.signal(next.id, "ready")
    assert has_element?(view, "#message-reply-text")

    view |> form("#message-form", message: %{body: "Good."}) |> render_submit()
    assert [%{payload: %{"body" => body}}] = inputs(next)
    assert body =~ ~s(conversation="earlier">The limits are tidy now.<)
  end

  test "a reply to a question that was answered elsewhere meanwhile is still sent", %{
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
    view |> form("#message-form", message: %{body: "A long, careful answer"}) |> render_submit()

    assert [_tap, %{payload: %{"body" => body, "reply_to" => %{"message" => ^seq}}}] =
             inputs(next)

    assert body =~ ~s( conversation="earlier" first_answer="📦 32 MB for both">)
    refute has_element?(view, "#message-reply")
    assert_push_event(view, "composer:clear", %{})
  end

  test "a message answered with a button keeps Reply, its choice, and takes more replies", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#messages-#{seq}-reactions-0") |> render_click()

    for words <- ["Sorry, 20 MB", "No, 64 MB"] do
      view |> element("#messages-#{seq}-reply") |> render_click()
      assert has_element?(view, "#message-reply-text", "Replying to: Which should stay?")
      submit(view, words)
      refute has_element?(view, "#message-reply")
    end

    assert [_tap, one, two] = inputs(session)
    assert %{"text" => "Sorry, 20 MB", "reply_to" => %{"message" => ^seq}} = one.payload
    assert %{"text" => "No, 64 MB", "reply_to" => %{"message" => ^seq}} = two.payload
    assert has_element?(view, "#messages-#{two.seq}-reply-to q", "Which should stay?")

    assert has_element?(view, "#messages-#{seq}-reactions-0[data-state=chosen][disabled]")
    assert has_element?(view, "#messages-#{seq}-reactions-1[data-state=off][disabled]")
    refute has_element?(view, "#needs-count")
  end

  test "one message pressed twice is sent once, as a further reply too", %{
    conn: conn,
    session: session
  } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    {:ok, _} = Reactions.choose(session, seq, "📦")
    {:ok, view, _html} = live(conn, ~p"/")
    message = %{"body" => "Sorry, 20 MB", "key" => String.duplicate("ab", 16)}

    for _ <- 1..2 do
      view |> element("#messages-#{seq}-reply") |> render_click()
      view |> form("#message-form") |> render_submit(%{"message" => message})
    end

    assert [_tap, _one] = inputs(session)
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

  test "pull requests are rows of their own, and a draft waits under Later", %{
    conn: conn,
    session: session
  } do
    {:ok, view, _html} = live(conn, ~p"/")
    urls = for number <- 1..4, do: ended_with_pr(session, number)
    refute has_element?(view, "#needs-heading")

    github(urls, ["passed", "failed", "draft", nil])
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

    github(urls, ["passed", "failed", "draft", "passed"])
    assert has_element?(view, "#needs-count", "3")
    assert has_element?(view, one)

    github(urls, [:merged, :closed, :merged, :merged])
    refute has_element?(view, "#needs-heading")
    refute has_element?(view, "#tasks-attention")
  end

  # An ended task with a pull request, whose address is returned.
  defp ended_with_pr(session, number) do
    url = "https://github.com/example/songs/pull/#{number}"
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "import-#{number}"})
    {:ok, _} = Sessions.set_pr_url(task.id, url)
    {:ok, _} = Tasks.cancel_task(session, task.id)
    url
  end

  # What GitHub says of each of `urls`: a state of an open one, at `head`.
  defp github(urls, states, head \\ @head) do
    answers = Map.new(Enum.zip(urls, states))

    Needs.pull_requests(DateTime.utc_now(), [], fn url ->
      case answers[url] do
        nil -> :unknown
        state when is_binary(state) -> {:open, state, head}
        over -> over
      end
    end)
  end

  defp working(session, name) do
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: name})
    :ok = Sessions.signal(task.id, "turn_started")
    Sessions.get_session(task.id)
  end

  # Opens the page with the row unfolded.
  defp open(conn, row) do
    {:ok, view, _html} = live(conn, ~p"/")

    unless has_element?(view, "#{row}[data-state=open]"),
      do: view |> element("#{row}-toggle") |> render_click()

    view
  end

  # Reply in the row, then `words` sent from the message box.
  defp type(view, row, words) do
    view |> element("#{row}-reply") |> render_click()
    submit(view, words)
  end

  defp submit(view, words),
    do: view |> form("#message-form", message: %{body: words}) |> render_submit()

  # The words that Reply puts in an empty message box.
  defp offered_words(view, row) do
    [click] =
      view
      |> element("#{row}-reply")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("phx-click")

    [words] =
      for ["dispatch", %{"event" => "joseph:insert"} = insert] <- Jason.decode!(click),
          do: insert["detail"]["text"]

    words
  end

  defp bodies(session), do: for(%{payload: %{"body" => body}} <- inputs(session), do: body)

  test "Reply in a question's row makes the next message the answer, and a later one a further reply",
       %{
         conn: conn,
         session: session
       } do
    seq = ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    :ok = Sessions.signal(session.id, "turn_started")
    view = open(conn, row)
    other = open(conn, row)

    for page <- [view, other] do
      page |> element("#{row}-reply") |> render_click()
      assert has_element?(page, "#message-reply-text", "Replying to: Which should stay?")
    end

    submit(view, "Neither: 50 MB")
    assert [%{payload: payload}] = inputs(session)
    assert %{"reply_to" => %{"message" => ^seq}, "answers" => %{"words" => words}} = payload
    assert words == "Neither: 50 MB"
    refute has_element?(view, "#message-reply")

    # The row keeps the answer in sight, and takes no other.
    assert has_element?(view, "#{row}[data-answered] #{row}-answer", "Neither: 50 MB")
    refute has_element?(view, "#{row}-reply")
    refute has_element?(view, "#{row}-reactions")
    refute has_element?(view, "#needs-count")

    # The same words from another page are the same message.
    assert submit(other, "Neither: 50 MB") =~ "You have answered this already: Neither: 50 MB"
    assert has_element?(other, "#message-reply")
    assert [_] = inputs(session)

    # Other words are a further reply, and leave the row's answer as it is.
    submit(other, "Make it 20 MB")
    assert [_, %{payload: %{"body" => body} = further}] = inputs(session)
    assert body =~ ~s( first_answer="Neither: 50 MB">)
    refute Map.has_key?(further, "answers")
    assert has_element?(view, "#{row}[data-answered] #{row}-answer", "Neither: 50 MB")

    # Once Joseph has it the row goes.
    :ok = Sessions.signal(session.id, "turn_ended")
    assert eventually(fn -> not has_element?(view, row) end)
  end

  test "a task's question is answered with Reply, and a late answer never meets the next one", %{
    conn: conn,
    session: session
  } do
    task = working(session, "menu-names")
    {:ok, _} = Tasks.request_input(task, "Short names, or long?")
    row = "#need-t-#{task.id}"
    view = open(conn, row)
    late = open(conn, row)
    late |> element("#{row}-reply") |> render_click()

    assert type(view, row, "Short names") =~ "Sent to the task menu-names."
    assert [%{payload: %{"body" => body}}] = inputs(task)
    assert body == "This answers your question:\n\n> Short names, or long?\n\nShort names"
    assert inputs(session) == []

    :ok = Sessions.signal(task.id, "turn_started")
    {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Delete the old names?")
    assert has_element?(late, "#{row}-text", "Delete the old names?")

    # The page that was replying to the first question still is, and says so.
    line = "Replying to: the task menu-names: Short names, or long?"
    assert has_element?(late, "#message-reply-text", line)
    assert submit(late, "Yes") =~ "Not sent:"
    refute_push_event(late, "composer:clear", %{}, 50)
    assert has_element?(late, "#message-reply-text", line)
    assert [_] = inputs(task)

    # Cancelled, it goes to Joseph, and as nobody's answer.
    late |> element("#message-reply-cancel") |> render_click()
    submit(late, "Yes")
    refute has_element?(late, "#flash-error")
    assert bodies(session) == ["Yes"]
    assert [_] = inputs(task)
  end

  test "files go with a reply to the session that it goes to", %{conn: conn, session: session} do
    task = working(session, "menu-names")
    {:ok, _} = Tasks.request_input(task, "Which font?")
    row = "#need-t-#{task.id}"
    view = open(conn, row)

    file = %{name: "font.png", content: "not really a png", type: "image/png"}
    view |> file_input("#attach-form", :attachments, [file]) |> render_upload("font.png")
    type(view, row, "This one")

    assert [%{payload: %{"attachments" => [%{"name" => "font.png"}]}}] = inputs(task)
    assert [%{name: "font.png"}] = Joseph.Attachments.list(task.id)
    assert Joseph.Attachments.list(session.id) == []
  end

  test "files stay with a reply that is refused, and go when it is sent anew", %{
    conn: conn,
    session: session
  } do
    task = working(session, "menu-names")
    {:ok, _} = Tasks.request_input(task, "Which font?")
    row = "#need-t-#{task.id}"
    view = open(conn, row)
    view |> element("#{row}-reply") |> render_click()
    attach(view)

    {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Which size?")
    assert submit(view, "This one") =~ "Not sent:"
    refute_push_event(view, "composer:clear", %{}, 50)
    assert has_element?(view, "#attachments-pending li", "font.png")
    assert inputs(task) == []

    type(view, row, "This one")
    assert [%{payload: %{"attachments" => [%{"name" => "font.png"}]}}] = inputs(task)
  end

  test "a file that cannot be stored leaves the text and the reply in the box", %{
    conn: conn,
    session: session
  } do
    ask(session, "Which font?", "Which font?")
    view = open(conn, row("Which font?"))
    view |> element("#{row("Which font?")}-reply") |> render_click()
    attach(view)
    # A file where the folder should be.
    paths = Application.get_env(:joseph, :paths)
    on_exit(fn -> Application.put_env(:joseph, :paths, paths) end)
    Application.put_env(:joseph, :paths, Keyword.put(paths, :uploads, __ENV__.file))

    assert submit(view, "This one") =~ "could not be stored"
    refute_push_event(view, "composer:clear", %{}, 50)
    assert has_element?(view, "#message-reply-text", "Which font?")
    assert inputs(session) == []
  end

  defp attach(view) do
    file = %{name: "font.png", content: "not really a png", type: "image/png"}
    view |> file_input("#attach-form", :attachments, [file]) |> render_upload("font.png")
  end

  test "a reply whose row has gone by the time it is asked for says so and is refused", %{
    conn: conn,
    session: session
  } do
    task = working(session, "menu-names")
    {:ok, view, _html} = live(conn, ~p"/")

    for key <- ["task:#{task.id}:4", "pull:https://example.com/pull/1@abc", "nonsense"] do
      render_hook(view, "reply", %{"key" => key})
      assert has_element?(view, "#message-reply-text", "something that has left the list")
      submit(view, "Yes")
      assert has_element?(view, "#flash-error", "Not sent:"), "no refusal for #{key}"
    end

    assert inputs(session) == []
    assert inputs(task) == []
  end

  test "a pull request is merged or mended from its row, for the commit that is shown", %{
    conn: conn,
    session: session
  } do
    url = ended_with_pr(session, 12)
    :ok = Sessions.signal(session.id, "turn_started")
    github([url], ["passed"])
    row = row("import-12")
    view = open(conn, row)
    assert has_element?(view, "#{row}-head", "a1a1a1a")
    refute has_element?(view, "#{row}-fix")
    merge = %{"key" => "pull:#{url}@#{@head}", "do" => "merge"}
    view |> element("#{row}-reply") |> render_click()
    assert has_element?(view, "#message-reply-text", "Pull request #12 at a1a1a1a, import-12")

    # Another commit is another matter: what was meant for the first is refused.
    github([url], ["failed"], @other_head)
    assert has_element?(view, "#{row}-head", "b2b2b2b")
    refute has_element?(view, "#{row}-merge")
    assert render_hook(view, "answer_need", merge) =~ "Not sent:"
    assert submit(view, "Merge it on Monday") =~ "Not sent:"
    assert inputs(session) == []

    view |> element("#{row}-fix", "Have the checks fixed") |> render_click()
    assert [body] = bodies(session)
    assert body =~ "Have the failed checks of pull request #12 fixed."
    assert body =~ "#{url} at commit #{@other_head}"
    assert has_element?(view, "#{row}[data-answered]")
  end

  test "words that were lost about an earlier commit are shown and not offered for this one", %{
    conn: conn,
    session: session
  } do
    url = ended_with_pr(session, 12)
    :ok = Sessions.signal(session.id, "turn_started")
    github([url], ["passed"])
    row = row("import-12")
    view = open(conn, row)
    type(view, row, "Merge it on Monday")
    [%{payload: %{"input_seq" => input}}] = inputs(session)
    github([url], ["passed"], @other_head)
    {:ok, _} = Sessions.cancel_input(session.id, input)

    assert has_element?(view, "#{row}-head", "b2b2b2b")

    assert has_element?(
             view,
             "#{row}-doubt",
             "about an earlier commit may or may not have arrived"
           )

    assert has_element?(view, "#{row}-doubt", "Merge it on Monday")
    assert offered_words(view, row) == ""
  end

  test "a pull request whose commit is not known has no button", %{conn: conn, session: session} do
    url = ended_with_pr(session, 12)
    github([url], ["passed"], nil)
    row = row("import-12")
    view = open(conn, row)
    assert has_element?(view, "#{row}-no-head")
    refute has_element?(view, "#{row}-merge")

    type(view, row, "Close it")
    assert bodies(session) == ["About #{url}: Close it"]
  end

  test "an answer that may not have arrived comes back with its words, and is not sent again", %{
    conn: conn,
    session: session
  } do
    ask(session, "Which should stay?", "Which upload limit?")
    row = row("Which upload limit?")
    :ok = Sessions.signal(session.id, "turn_started")
    view = open(conn, row)
    type(view, row, "Neither: 50 MB")
    [%{payload: %{"input_seq" => input}}] = inputs(session)
    {:ok, _} = Sessions.cancel_input(session.id, input)

    assert has_element?(view, "#needs-count", "1")
    assert has_element?(view, "#{row}-doubt", "may or may not have arrived: Neither: 50 MB")
    assert offered_words(view, row) == "Neither: 50 MB"
    assert [_] = inputs(session)

    view |> element("#{row}-arrived") |> render_click()
    assert has_element?(view, "#tasks-action-status", "Noted: your answer arrived.")
    refute has_element?(view, row)
    assert [_] = inputs(session)
  end

  test "an answer that a task still waits for cannot be said to have arrived", %{
    conn: conn,
    session: session
  } do
    task = working(session, "menu-names")
    {:ok, _} = Tasks.request_input(task, "Short names, or long?")
    row = "#need-t-#{task.id}"
    view = open(conn, row)
    # The terminal shows a dialog, so the answer stays in the queue.
    Joseph.Harness.Fake.hold_send(:dialog)
    type(view, row, "Short names")
    [%{payload: %{"input_seq" => input}}] = inputs(task)
    {:ok, _} = Sessions.cancel_input(task.id, input)
    Joseph.Harness.Fake.hold_send(nil)

    assert has_element?(view, "#{row}-doubt", "Short names")
    refute has_element?(view, "#{row}-arrived")
    assert has_element?(view, "#{row}-reply")
  end

  test "a question about a pull request says which commit its answer is for", %{
    conn: conn,
    session: session
  } do
    url = ended_with_pr(session, 12)
    github([url], ["passed"])
    ask(session, "Merge #{url}?", "Merge the import?")
    row = row("Merge the import?")
    assert conn |> open(row) |> has_element?(row, "#{url} is at commit a1a1a1a")
  end

  test "a prompt in a terminal has a way to it and no Reply; an ended task's words go to Joseph",
       %{
         conn: conn,
         session: session
       } do
    blocked = working(session, "menu-names")
    mark(blocked, "blocked")
    row = "#need-t-#{blocked.id}"
    view = open(conn, row)
    refute has_element?(view, "#{row}-reply")
    assert has_element?(view, "a#{row}-task", "Answer in its terminal")

    mark(blocked, "stopped_without_report")
    view = open(conn, row)
    type(view, row, "Carry on")
    assert bodies(blocked) == ["Carry on"]
    assert inputs(session) == []

    failed = working(session, "menu-colours")
    {:ok, _} = Tasks.fail_task(failed, "The build broke.")
    failed.id |> Sessions.get_session() |> mark("failed")
    row = "#need-t-#{failed.id}"

    view = open(conn, row)
    type(view, row, "Try once more")
    assert ["About the task menu-colours: Try once more"] = bodies(session)
  end

  test "a paused chain is resumed or ended in its row, for the pause that is shown", %{
    conn: conn,
    session: session
  } do
    [x, y] =
      Enum.sort([working(session, "menu-names").id, working(session, "menu-layout").id])

    link =
      Repo.insert!(%Joseph.Messages.Link{
        a_id: x,
        b_id: y,
        purpose: "the names",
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
        pauses: 2
      })

    row = "#need-c-c_#{chain.id}"
    view = open(conn, row)
    assert has_element?(view, "#needs-count", "1")
    assert has_element?(view, "#{row}-text", "message each other about the names")
    assert has_element?(view, "a#{row}-other-task")
    refute has_element?(view, "#{row}-reply")

    # An End from a page that shows the pause before this one ends nothing.
    old = %{"key" => "chain:c_#{chain.id}:1", "do" => "end"}
    assert render_hook(view, "answer_need", old) =~ "Not sent:"
    assert %{status: "paused"} = Repo.reload!(chain)

    view |> element("#{row}-end", "End the exchange") |> render_click()
    assert %{status: "ended"} = Repo.reload!(chain)
    refute has_element?(view, row)
  end
end
