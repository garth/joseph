defmodule JosephWeb.DashboardLiveTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Sessions
  alias Joseph.Tasks

  defp coordinator do
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    session
  end

  test "offers to start Joseph when there is none", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#coordinator-missing", "Joseph is not running")
    refute has_element?(view, "#message-form")

    view |> element("#start-coordinator") |> render_click()

    assert has_element?(view, "#message-form")
    assert %{kind: "coordinator"} = Sessions.coordinator()
  end

  test "the toolbar shows no status chip for idle, starting or running", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    assert %{status: "idle"} = Sessions.get_session(session.id)
    refute has_element?(view, "#conversation-top .glass-chip")
    # The "Working" line is drawn but hidden, so that it can fade in.
    assert has_element?(view, ~s(#coordinator-busy[data-shown="false"]))
    # The list says the same, which picks the timing of its padding's slide.
    assert has_element?(view, ~s(#messages[data-float-shown="false"]))

    :ok = Sessions.signal(session.id, "turn_started")
    assert %{status: "running"} = Sessions.get_session(session.id)
    render(view)
    refute has_element?(view, "#conversation-top .glass-chip")
    assert has_element?(view, ~s(#coordinator-busy[data-shown="true"]), "Working")
    assert has_element?(view, ~s(#messages[data-float-shown="true"]))

    :ok = Sessions.signal(session.id, "turn_ended")
    assert %{status: "idle"} = Sessions.get_session(session.id)
    render(view)
    assert has_element?(view, ~s(#coordinator-busy[data-shown="false"]))
    assert has_element?(view, ~s(#messages[data-float-shown="false"]))
  end

  test "a message goes to Joseph and its reply appears", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#messages-empty")

    # The conversation is with Joseph, and its area has no label that
    # calls it anything else.
    assert has_element?(view, "#conversation h1", "Joseph")
    refute has_element?(view, "#conversation header", "Coordinator")

    view |> form("#message-form", message: %{body: "Fix ticket X"}) |> render_submit()

    assert [%{body: "Fix ticket X", sender: "user"}] =
             Sessions.list_inputs(session.id)

    assert render(view) =~ "Fix ticket X"

    # The paragraph keeps white space, so there must be none around the text.
    assert view |> element("#messages p", "Fix ticket X") |> render() =~ ">Fix ticket X</p>"

    {:ok, _} = Tasks.notify_user(Sessions.get_session(session.id), "On it.")
    assert render(view) =~ "On it."

    # What Joseph says is Markdown; what the user typed is not.
    {:ok, _} = Tasks.notify_user(Sessions.get_session(session.id), "The task **finished**.")
    assert has_element?(view, "#messages .markdown strong", "finished")
    refute has_element?(view, "#messages .markdown", "Fix ticket X")
  end

  test "the conversation's buttons have names when they are only icons", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "button#new-conversation[aria-label='Reset conversation'][title='Reset conversation']"
           )

    assert has_element?(
             view,
             "a#coordinator-session-link[aria-label='Terminal and log'][title='Terminal and log']" <>
               "[href='/sessions/#{session.id}']"
           )
  end

  test "what opens a terminal carries the terminal icon", %{conn: conn} do
    session = coordinator()
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "fix-login"})
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#coordinator-session-link .hero-command-line-mini")
    assert has_element?(view, "a#task-#{task.id}-session .hero-command-line-mini")
  end

  test "the conversation has a button back to its end", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#messages[phx-hook=ScrollBottom][data-jump=messages-jump]")
    assert has_element?(view, "#messages-jump[phx-update=ignore]")
    # The hook shows the button; until then it is out of reach.
    assert has_element?(view, "button#messages-jump-button[inert][aria-label][data-label]")
    assert has_element?(view, "#messages-jump-button [data-count][hidden]")

    # Only what others say is counted as new, so the user's own are marked.
    view |> form("#message-form", message: %{body: "Fix ticket X"}) |> render_submit()
    {:ok, _} = Tasks.notify_user(Sessions.get_session(session.id), "On it.")

    assert has_element?(view, "#messages > [data-own]", "Fix ticket X")
    assert has_element?(view, "#messages > :not([data-own])", "On it.")
    refute has_element?(view, "#messages > [data-own]", "On it.")
    assert has_element?(view, "#messages-jump-button")
  end

  test "an empty message is not sent", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#message-form", message: %{body: "   "}) |> render_submit()
    assert Sessions.list_inputs(session.id) == []

    # Line breaks and tabs alone are white space too.
    view |> form("#message-form", message: %{body: " \r\n\n\t \n"}) |> render_submit()
    assert Sessions.list_inputs(session.id) == []
    assert has_element?(view, "#messages-empty")
    refute has_element?(view, "#messages p.whitespace-pre-wrap")
  end

  test "a message keeps its line breaks", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    # A browser may send each line break as a carriage return and a line
    # feed. The empty line in the middle is part of the message.
    body = "\r\nFirst line\r\nSecond line\r\n\r\nLast line\r\n"
    view |> form("#message-form", message: %{body: body}) |> render_submit()

    text = "First line\nSecond line\n\nLast line"
    assert [%{body: ^text, sender: "user"}] = Sessions.list_inputs(session.id)

    # The bubble keeps white space, so the text is there as it was typed,
    # with nothing before or after it to show as an empty line.
    assert has_element?(view, "#messages p.whitespace-pre-wrap")
    assert view |> element("#messages p.whitespace-pre-wrap") |> render() =~ ">#{text}</p>"

    # It is the same when the page is loaded again from the log.
    {:ok, again, _html} = live(conn, ~p"/")
    assert again |> element("#messages p.whitespace-pre-wrap") |> render() =~ ">#{text}</p>"
  end

  test "the message box takes several lines and has a name", %{conn: conn} do
    coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "textarea#message-body[phx-hook=Composer][rows='1'][aria-label]")
    # The send button is an icon alone, with its name for a screen reader.
    assert has_element?(view, "#message-send[type=submit][aria-label=Send]")
    refute has_element?(view, "#message-send", "Send")

    # The browser keeps the draft and the box's height, so the server must
    # leave the box alone when it sends a change to the page.
    assert has_element?(view, "#message-form [phx-update=ignore] > #message-body")
  end

  test "a picture in a message opens over the page, in the same window", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    file = "/files/#{session.id}/shot.png"
    {:ok, _} = Tasks.notify_user(Sessions.get_session(session.id), "![The new page](#{file})")

    # The picture is a link to its file, so the keyboard reaches it and it
    # can still be opened in a new tab by hand. It does not ask for one.
    picture = "#messages a.file-image[href='#{file}'][aria-haspopup=dialog]"
    assert has_element?(view, picture <> " > img[src='#{file}'][alt='The new page']")
    refute has_element?(view, "#messages a.file-image[target]")

    # Any other link in a message still opens in a new tab.
    {:ok, _} = Tasks.notify_user(Sessions.get_session(session.id), "[docs](https://example.com)")
    assert has_element?(view, "#messages a[href='https://example.com'][target=_blank]")

    # The browser opens and closes the dialog, so the server must leave it
    # alone when it sends a change to the page.
    assert has_element?(view, "#image-viewer[phx-hook=ImageViewer][phx-update=ignore]")
    dialog = "#image-viewer > dialog[role=dialog][aria-modal=true][aria-label]"
    assert has_element?(view, dialog <> ":not([open])")
    assert has_element?(view, dialog <> " img#image-viewer-image[alt]")

    assert has_element?(
             view,
             dialog <> " button#image-viewer-close[aria-label='Close the image']"
           )

    assert has_element?(
             view,
             dialog <> " a#image-viewer-original[target=_blank]",
             "Open original"
           )

    # Next and previous are the hook's to show, when a message has more
    # than one picture.
    assert has_element?(view, dialog <> " button#image-viewer-previous[hidden][aria-label]")
    assert has_element?(view, dialog <> " button#image-viewer-next[hidden][aria-label]")
    assert has_element?(view, dialog <> " #image-viewer-count[hidden]")
  end

  test "a link to a picture in a message opens in the viewer too", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    file = "/files/#{session.id}/phone.png"

    {:ok, _} =
      Tasks.notify_user(
        Sessions.get_session(session.id),
        "More: [phone](#{file}), [report](/files/#{session.id}/report.pdf)"
      )

    # Without the hook, and on a modified click, it opens in a new tab.
    assert has_element?(
             view,
             "#messages .markdown a.file-view[href='#{file}'][aria-haspopup=dialog][target=_blank]",
             "phone"
           )

    assert has_element?(view, "#messages a.file-open[target=_blank]:not([aria-haspopup])")
  end

  test "tasks appear, change and go as they do on the server", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#tasks-empty")

    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "fix-login"})
    assert has_element?(view, "#task-#{task.id}", "fix-login")
    assert has_element?(view, "#task-#{task.id}", "running")
    assert has_element?(view, "#task-count", "1")

    {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
    assert has_element?(view, "#task-#{task.id}", "completed")

    {:ok, _} = Tasks.archive_task(session, task.id)
    refute has_element?(view, "#task-#{task.id}")
    assert has_element?(view, "#task-count", "0")

    # Archived tasks can be shown, so their pages and files stay in reach.
    view |> element("#tasks-group-archived-toggle") |> render_click()
    assert has_element?(view, "#task-#{task.id}", "archived")

    view |> element("#tasks-group-archived-toggle") |> render_click()
    refute has_element?(view, "#task-#{task.id}")
  end

  test "a finished task's card archives it, and an archived one's unarchives it",
       %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "fix-login"})
    card = "#task-#{task.id}"

    # A task still at work has no such button, only the session link.
    assert has_element?(view, "#{card}-session")
    refute has_element?(view, "#{card}-archive")
    refute has_element?(view, "#{card}-unarchive")

    {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})

    assert has_element?(
             view,
             "#{card}-archive[aria-label='Archive task fix-login'][title='Archive task']"
           )

    # The session link is still there, above it.
    assert has_element?(view, "#{card}-session[href='/sessions/#{task.id}']")

    view |> element("#{card}-archive") |> render_click()
    assert %{status: "archived"} = Sessions.get_session(task.id)
    refute has_element?(view, card)
    assert has_element?(view, "#task-count", "0")

    view |> element("#tasks-group-archived-toggle") |> render_click()
    assert has_element?(view, card, "archived")
    refute has_element?(view, "#{card}-archive")

    assert has_element?(
             view,
             "#{card}-unarchive[aria-label='Unarchive task fix-login'][title='Unarchive task']"
           )

    view |> element("#{card}-unarchive") |> render_click()
    assert %{status: "completed", archived_at: nil} = Sessions.get_session(task.id)
    assert has_element?(view, card, "completed")
    assert has_element?(view, "#{card}-archive")
  end

  test "failed and cancelled tasks can be archived from the card", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    {:ok, failed} = Tasks.start_task(session, %{brief: "a", name: "one"})
    {:ok, cancelled} = Tasks.start_task(session, %{brief: "b", name: "two"})
    {:ok, _} = Tasks.fail_task(failed, "broke")
    {:ok, _} = Tasks.cancel_task(session, cancelled.id)

    for task <- [failed, cancelled] do
      view |> element("#task-#{task.id}-archive") |> render_click()
      refute has_element?(view, "#task-#{task.id}")
    end

    # Unarchived, each goes back to how it ended.
    view |> element("#tasks-group-archived-toggle") |> render_click()
    view |> element("#task-#{failed.id}-unarchive") |> render_click()
    view |> element("#task-#{cancelled.id}-unarchive") |> render_click()
    assert %{status: "failed"} = Sessions.get_session(failed.id)
    assert %{status: "cancelled"} = Sessions.get_session(cancelled.id)
  end

  test "a task unarchived elsewhere comes back to the list", %{conn: conn} do
    session = coordinator()
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "fix-login"})
    {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
    {:ok, _} = Tasks.archive_task(session, task.id)

    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#task-#{task.id}")

    {:ok, _} = Tasks.unarchive_task(session, task.id)
    assert has_element?(view, "#task-#{task.id}-archive")
    assert has_element?(view, "#task-count", "1")
  end

  test "on a narrow screen the tasks are in a panel with a button to open it", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    # The button is in the page's header and names the panel it opens.
    assert has_element?(
             view,
             "header button#tasks-open[aria-label='Tasks'][aria-controls='tasks-panel']" <>
               "[aria-expanded='false'][title='Tasks']"
           )

    # It comes after the settings button and is the last thing in the
    # header, so it is at the right-hand edge, where the panel slides in.
    assert has_element?(view, "header #settings-menu + button#tasks-open:last-child")

    # The list is inside the panel, which starts closed.
    assert has_element?(view, "section#tasks-panel[aria-label='Tasks'] #tasks")
    refute has_element?(view, "#tasks-panel[data-open]")
    refute has_element?(view, "#tasks-backdrop[data-open]")

    # It closes by its own button, by the backdrop and by Escape.
    assert has_element?(view, "#tasks-panel button#tasks-close[aria-label='Close the tasks']")
    assert has_element?(view, "#tasks-backdrop[phx-click]")
    assert has_element?(view, "#tasks-panel[phx-window-keydown][phx-key='escape']")

    # Opening and closing happen in the browser, with nothing sent to the
    # server, so the list in the panel goes on changing either way.
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "fix-login"})
    assert has_element?(view, "#tasks-panel #task-#{task.id}", "running")

    {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
    assert has_element?(view, "#tasks-panel #task-#{task.id}", "completed")
  end

  test "the dashboard fills the screen and other pages scroll as documents", %{conn: conn} do
    coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    # The page itself does not scroll; the messages do, inside it.
    assert has_element?(view, "#app.app-fill.overflow-hidden")
    assert has_element?(view, "#app.app-fill #conversation #messages.overflow-y-auto")
    assert has_element?(view, "#app.app-fill #conversation #message-form")

    {:ok, other, _html} = live(conn, other_page())
    refute has_element?(other, "#app.app-fill")
  end

  test "with no messages the message box is still at the bottom of the screen", %{conn: conn} do
    # The messages fill the conversation, which is as tall as the page,
    # whatever is in them, and what comes after them floats over their
    # end, at the bottom (the "scrolling under the glass" rules in app.css).
    messages = "#app.app-fill #conversation.under > #messages.under-scroll"
    bottom = "#conversation.under > #conversation-bottom.under-bottom"

    # Joseph not running: the button to start it stands where the box will.
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, messages <> " > #messages-empty")
    assert has_element?(view, messages <> " ~ #conversation-bottom > #coordinator-missing")
    assert has_element?(view, bottom <> " > #coordinator-missing")

    # A conversation with nothing said in it yet. The words for that are
    # inside the messages, where they cannot push the box.
    coordinator()
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, messages <> " > #messages-empty")
    assert has_element?(view, messages <> " ~ #conversation-bottom > #message-form")
    assert has_element?(view, bottom <> " > #message-form")
    refute has_element?(view, "#messages > :not(#messages-empty)")
  end

  test "the tasks button counts the tasks that wait for the user", %{conn: conn} do
    session = coordinator()
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "fix-login"})
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#tasks-attention")

    {:ok, _} = Tasks.request_input(task, "Which branch?")
    assert has_element?(view, "#tasks-open #tasks-attention", "1")
    assert has_element?(view, "#tasks-open[aria-label='Tasks, 1 needs you']")

    {:ok, _} = Tasks.complete_task(Sessions.get_session(task.id), %{outcome: "done"})
    refute has_element?(view, "#tasks-attention")
    assert has_element?(view, "#tasks-open[aria-label='Tasks, all done']")
  end

  test "a task that stopped without a report stands out and is counted", %{conn: conn} do
    Application.put_env(:joseph, :unreported_stop_grace, 0)
    on_exit(fn -> Application.put_env(:joseph, :unreported_stop_grace, nil) end)

    session = coordinator()
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "fix-login"})
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#task-#{task.id} [data-attention]")

    # The first stop gets the task a reminder, the second is reported.
    :ok = Sessions.signal(task.id, "turn_ended", %{"last_assistant_message" => "Which branch?"})
    refute has_element?(view, "#tasks-attention")
    :ok = Sessions.signal(task.id, "turn_ended", %{"last_assistant_message" => "Which branch?"})

    assert has_element?(
             view,
             "#task-#{task.id} [data-attention=stopped_without_report]",
             "stopped, no report"
           )

    assert has_element?(view, "#tasks-open #tasks-attention", "1")

    {:ok, _} = Tasks.send_to_task(session, task.id, "main")
    refute has_element?(view, "#task-#{task.id} [data-attention]")
    refute has_element?(view, "#tasks-attention")
  end

  test "Joseph shows its harness, model and effort", %{conn: conn} do
    session = coordinator()
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(
             view,
             "#coordinator-settings",
             "claude-code"
           )

    :ok = Sessions.signal(session.id, "turn_ended", %{"effort" => "medium"})

    assert has_element?(
             view,
             "#coordinator-settings #coordinator-effort.hidden.sm\\:inline",
             "medium"
           )

    assert JosephWeb.JosephComponents.model_label(%{
             harness: "claude-code",
             model: nil,
             model_in_use: "claude-opus-5-5",
             effort: "medium",
             effort_in_use: "medium"
           }) == "opus 5.5"

    refute has_element?(view, "#coordinator-settings[title]")
  end

  test "a task card shows its harness, with its model and effort in short", %{conn: conn} do
    session = coordinator()
    {:ok, plain} = Tasks.start_task(session, %{brief: "a", name: "plain"})
    {:ok, view, _html} = live(conn, ~p"/")

    # Left to the harness, with nothing reported, the harness is shown alone.
    assert settings_text(view, plain.id) == "claude-code"

    {:ok, chosen} = Tasks.start_task(session, %{brief: "a", model: "opus", effort: "high"})
    assert settings_text(view, chosen.id) == "claude-code · opus · high"

    assert has_element?(
             view,
             "#task-#{chosen.id}-settings[title='claude-code · model opus · effort high']"
           )

    :ok = Sessions.signal(plain.id, "turn_ended", %{"model" => "claude-fable-5-2"})
    assert settings_text(view, plain.id) == "claude-code · fable 5.2"

    :ok =
      Sessions.signal(chosen.id, "turn_ended", %{
        "model" => "claude-opus-5-5",
        "effort" => "medium"
      })

    assert settings_text(view, chosen.id) == "claude-code · opus 5.5 · medium"

    assert has_element?(
             view,
             "#task-#{chosen.id}-settings[title='claude-code · model opus (claude-opus-5-5 in use) · effort high (medium in use)']"
           )
  end

  defp settings_text(view, id) do
    view
    |> element("#task-#{id}-settings")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end

  test "a task's card shows its latest progress note while it is open", %{conn: conn} do
    session = coordinator()
    {:ok, quiet} = Tasks.start_task(session, %{brief: "a", name: "quiet"})
    {:ok, task} = Tasks.start_task(session, %{brief: "b", name: "busy"})
    {:ok, view, _html} = live(conn, ~p"/")

    refute has_element?(view, "#task-#{task.id}-note")

    # The note arrives live, and the next one takes its place.
    {:ok, _} = Tasks.report_progress(task, "Schema migrated")
    assert has_element?(view, "#task-#{task.id}-note", "Schema migrated")
    refute has_element?(view, "#task-#{task.id}-note[data-important]")

    long = "Rewriting " <> String.duplicate("averyveryverylongword", 20)
    {:ok, _} = Tasks.report_progress(task, long, nil, important: true)
    assert has_element?(view, "#task-#{task.id}-note[data-important]", long)
    refute has_element?(view, "#task-#{task.id}-note", "Schema migrated")

    # A long note is cut to two lines and breaks inside a word, so the
    # card keeps its width.
    assert has_element?(view, "#task-#{task.id}-note span.line-clamp-2.break-words")
    assert has_element?(view, "#task-#{task.id}-note time[phx-hook=LocalTime]")
    refute has_element?(view, "#task-#{quiet.id}-note")

    # A page opened later shows it too.
    {:ok, later, _html} = live(conn, ~p"/")
    assert has_element?(later, "#task-#{task.id}-note[data-important]", long)

    # A finished task has its report, so the note goes.
    {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
    refute has_element?(view, "#task-#{task.id}-note")
  end

  test "a task in a turn with no recent progress note says so on its card", %{conn: conn} do
    Application.put_env(:joseph, :progress_reminder_after, 60_000)
    on_exit(fn -> Application.put_env(:joseph, :progress_reminder_after, nil) end)

    session = coordinator()
    {:ok, task} = Tasks.start_task(session, %{brief: "b", name: "busy"})
    {:ok, idle} = Tasks.start_task(session, %{brief: "c", name: "idle"})
    :ok = Sessions.signal(idle.id, "turn_ended", %{})

    # Fresh: the line is there for the browser to show later, hidden.
    {:ok, view, _html} = live(conn, ~p"/")
    line = "#task-#{task.id}-no-note"
    assert has_element?(view, "#{line}[phx-hook=NoteAge][hidden]")

    # The limit is lowered here and not from the start, since a busy
    # machine can take longer than any short one to open the page.
    Application.put_env(:joseph, :progress_reminder_after, 40)
    Process.sleep(60)
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, line, "No progress note for 0 min")
    refute has_element?(view, "#{line}[hidden]")
    assert has_element?(view, "#{line}[data-since][data-after=\"40\"]")

    # Only a task in a turn has it.
    refute has_element?(view, "#task-#{idle.id}-no-note")

    # A note starts the count again, live.
    {:ok, note} = Tasks.report_progress(task, "Parser done")
    since = DateTime.to_iso8601(note.inserted_at)
    assert has_element?(view, "#{line}[data-since=\"#{since}\"]")

    # With the reminder off there is no line.
    Application.put_env(:joseph, :progress_reminder_after, nil)
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, line)
  end

  test "the words of the no-note line" do
    assert JosephWeb.JosephComponents.no_note_text(25 * 60_000) == "No progress note for 25 min"

    assert JosephWeb.JosephComponents.no_note_text(65 * 60_000) ==
             "No progress note for 1 h 5 min"
  end

  test "a task with a pull request shows it as a link beside the task", %{conn: conn} do
    session = coordinator()
    {:ok, plain} = Tasks.start_task(session, %{brief: "a", name: "plain"})
    {:ok, task} = Tasks.start_task(session, %{brief: "b", name: "with-pr"})
    {:ok, view, _html} = live(conn, ~p"/")

    refute has_element?(view, "#task-#{task.id}-pr")

    url = "https://github.com/example/app/pull/7"
    {:ok, _} = Tasks.complete_task(task, %{outcome: "done", pr_url: url})

    assert has_element?(
             view,
             ~s(#task-#{task.id}-pr[href="#{url}"][target="_blank"]),
             "Pull request #7"
           )

    # The links on the card do not hold the link to the pull request.
    assert has_element?(view, ~s(#task-#{task.id}-session[href="/sessions/#{task.id}"]))
    refute has_element?(view, "#task-#{task.id}-link #task-#{task.id}-pr")
    refute has_element?(view, "#task-#{task.id}-session #task-#{task.id}-pr")
    refute has_element?(view, "#task-#{plain.id}-pr")

    # A page opened later shows it too.
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#task-#{task.id}-pr", "Pull request #7")
  end

  test "a new conversation replaces Joseph's session", %{conn: conn} do
    session = coordinator()
    {:ok, _} = Coordinator.send_message("the word is marmalade")
    {:ok, view, _html} = live(conn, ~p"/")
    assert render(view) =~ "the word is marmalade"

    # The button asks first, in the app's own dialog (confirm_dialog.js),
    # as something that cannot be taken back. Its OK sends the click on.
    assert has_element?(
             view,
             ~s(#new-conversation[data-confirm="Reset the conversation?"]) <>
               ~s([data-confirm-detail*="kept in History"]) <>
               ~s([data-confirm-action="Reset"][data-confirm-tone="danger"])
           )

    view |> element("#new-conversation") |> render_click()

    assert Sessions.coordinator().id != session.id
    assert Sessions.get_session(session.id).status == "cancelled"
    refute render(view) =~ "the word is marmalade"
    assert has_element?(view, "#messages-empty")
  end

  test "the page carries the app's own confirmation dialog", %{conn: conn} do
    coordinator()
    html = conn |> get(~p"/") |> html_response(200) |> LazyHTML.from_document()
    found = &(LazyHTML.query(html, &1) |> Enum.count())

    # A native modal dialog, outside LiveView's container, named by its
    # title, with a button that does nothing and one that goes ahead.
    assert found.(
             ~s(body > dialog#confirm-dialog[role="alertdialog"][aria-modal="true"]) <>
               ~s([aria-labelledby="confirm-dialog-title"])
           ) == 1

    assert found.("#confirm-dialog h2#confirm-dialog-title[data-confirm-dialog-title]") == 1

    assert found.("#confirm-dialog p#confirm-dialog-detail[data-confirm-dialog-detail][hidden]") ==
             1

    assert found.(~s(#confirm-dialog button#confirm-dialog-cancel[type="button"])) == 1
    assert found.(~s(#confirm-dialog button#confirm-dialog-confirm[type="button"])) == 1
    assert found.("[data-phx-main] #confirm-dialog") == 0
  end

  test "a permission request can be allowed from the dashboard", %{conn: conn} do
    session = coordinator()
    {:ok, task} = Tasks.start_task(session, %{brief: "a", name: "builder"})
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#permissions")

    asking =
      Task.async(fn ->
        Sessions.request_permission(task.id, %{
          tool_name: "Bash",
          tool_input: %{command: "make install"}
        })
      end)

    [request] = wait_for(fn -> Sessions.open_permissions() end)
    key = "#{task.id}-#{request.seq}"

    assert has_element?(view, "#permission-#{key}", "make install")
    assert has_element?(view, "#permission-#{key}", "builder")

    view |> element("#allow-#{key}") |> render_click()

    assert {:ok, %{behavior: "allow"}} = Task.await(asking)
    refute has_element?(view, "#permissions")

    answered = task.id |> Sessions.list_events() |> Enum.find(&(&1.type == "permission_answered"))
    assert %{sender: "user", device: device} = answered
    assert is_binary(device)
  end

  # At the lg width the tasks' upper stack comes after the requests in the
  # page, and its frost runs up to the top of the screen. On the same
  # z-index it was drawn over the requests and blurred them.
  test "permission requests are drawn above the stacks that float over the lists",
       %{conn: conn} do
    coordinator()
    {:ok, task} = Tasks.start_task(coordinator(), %{brief: "a", name: "builder"})
    {:ok, view, _html} = live(conn, ~p"/")

    asking =
      Task.async(fn ->
        Sessions.request_permission(task.id, %{tool_name: "Bash", tool_input: %{command: "ls"}})
      end)

    [_request] = wait_for(fn -> Sessions.open_permissions() end)

    [class] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#permissions")
      |> LazyHTML.attribute("class")

    [_, requests] = Regex.run(~r/(?:^|\s)z-(\d+)(?:\s|$)/, class)

    css = File.read!(Path.expand("../../../assets/css/app.css", __DIR__))

    [_, stacks] =
      Regex.run(~r/\.under-top, \.under-bottom \{[^}]*?z-index: (\d+);/s, css)

    assert String.to_integer(requests) > String.to_integer(stacks)

    Task.shutdown(asking, :brutal_kill)
  end

  defp wait_for(fun, attempts \\ 250) do
    case fun.() do
      [] when attempts > 0 ->
        Process.sleep(20)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end
end
