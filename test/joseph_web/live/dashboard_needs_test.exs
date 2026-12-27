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

  defp inputs(session),
    do: Enum.filter(Sessions.list_events(session.id), &(&1.type == "input_queued"))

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

    assert_push_event(view, "needs:answered", %{id: ^id})
    assert has_element?(view, "#{row}-answer[tabindex='-1']")

    # A tap on the message's own button leaves the focus where it is.
    again = ask(session, "And the timeout?", "Which timeout?")
    assert again != seq
    view |> element("#messages-#{again}-reactions-0") |> render_click()
    refute_push_event(view, "needs:answered", %{}, 50)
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
end
