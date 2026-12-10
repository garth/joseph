defmodule JosephWeb.SessionAttachmentsTest do
  use JosephWeb.ConnCase

  import Joseph.AttachmentFixtures
  import Joseph.SessionHelpers
  import Phoenix.LiveViewTest

  alias Joseph.Attachments
  alias Joseph.Sessions

  setup do
    stop_sessions_on_exit()
    clear_uploads_on_exit()
    Joseph.Harness.Fake.observe()

    session = create_session(%{harness: "claude-code", name: "builder"})
    {:ok, _} = Sessions.send_input(session.id, %{body: "Build it", sender: "user"})
    {:ok, session} = Sessions.start(session.id)
    :ok = Sessions.signal(session.id, "turn_ended")
    %{session: Sessions.get_session(session.id)}
  end

  defp upload(view, name, content, type) do
    input =
      file_input(view, "#attach-form", :attachments, [%{name: name, content: content, type: type}])

    render_upload(input, name)
  end

  test "the message box has the same controls as the dashboard's", %{conn: conn, session: session} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")

    assert has_element?(
             view,
             "#input-box > button#attach-files[type=button][aria-label='Attach files']" <>
               "[data-attach=attach-form]"
           )

    assert has_element?(view, "form#attach-form[phx-hook=Attach][data-box=input-body]")
    assert has_element?(view, "#attach-form input[type=file][multiple]")
    assert has_element?(view, "#session-main.attach-drop[phx-drop-target][data-drop-label]")
    refute has_element?(view, "#attachments-pending")
  end

  test "files go straight to the session with the message, by path", %{
    conn: conn,
    session: session
  } do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")

    upload(view, "Login page.png", png(), "image/png")
    assert has_element?(view, "#attachments-pending li[data-state=ready]", "Login page.png")
    assert has_element?(view, "#input-form[data-has-attachments]")

    view |> form("#input-form", message: %{body: "Make it look like this"}) |> render_submit()

    assert [shot] = Attachments.list(session.id)
    path = Attachments.path(shot)

    session_id = session.id
    assert_received {:harness, :send, ^session_id, given}

    assert String.starts_with?(
             given,
             "Make it look like this\n\n<joseph-attachments count=\"1\">"
           )

    assert given =~ "id: #{shot.id}\n"
    assert given =~ "path: #{path}\n"
    assert File.read!(path) == png()

    refute has_element?(view, "#attachments-pending")
    assert_push_event(view, "composer:clear", %{})

    # The log shows what the agent was given.
    assert render(view) =~ path
  end

  test "a message may be files alone", %{conn: conn, session: session} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")
    upload(view, "notes.txt", "hello", "text/plain")

    view |> form("#input-form", message: %{body: " "}) |> render_submit()

    assert [%{name: "notes.txt"}] = Attachments.list(session.id)

    assert [_brief, %{body: "<joseph-attachments count=\"1\">" <> _}] =
             Sessions.list_inputs(session.id)
  end

  test "white space alone is still not a message", %{conn: conn, session: session} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")
    view |> form("#input-form", message: %{body: " "}) |> render_submit()

    assert [_brief] = Sessions.list_inputs(session.id)
  end

  test "a file cannot be sent while it is uploading", %{conn: conn, session: session} do
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")

    input =
      file_input(view, "#attach-form", :attachments, [
        %{name: "big.bin", content: String.duplicate("x", 1_000)}
      ])

    render_upload(input, "big.bin", 50)

    view |> form("#input-form", message: %{body: "Here"}) |> render_submit()

    assert has_element?(view, "#attachments-pending-notice[role=alert]", "finish uploading")
    assert [_brief] = Sessions.list_inputs(session.id)
  end

  test "a session that has ended has no way to attach", %{conn: conn, session: session} do
    {:ok, _} = Sessions.cancel(session.id, %{sender: "user"})
    {:ok, view, _html} = live(conn, ~p"/sessions/#{session.id}")

    refute has_element?(view, "#input-form")
    refute has_element?(view, "#attach-form")
    refute has_element?(view, "#attach-files")
    refute has_element?(view, "#session-main[phx-drop-target]")
    refute has_element?(view, "#session-main.attach-drop")
  end
end
