defmodule JosephWeb.DashboardRepliesTest do
  # The Reply button on Joseph's messages, the line above the message box
  # while a reply is being written, and the quote on a reply once sent.
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Coordinator
  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    Joseph.AttachmentFixtures.clear_uploads_on_exit()
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{session: Sessions.get_session(session.id)}
  end

  defp say(session, text) do
    {:ok, event} = Tasks.notify_user(session, text, nil, nil, ["Fitness"])
    :ok = Sessions.signal(session.id, "turn_ended")
    event.seq
  end

  defp last_input(session), do: session.id |> Sessions.list_inputs() |> List.last()

  defp last_queued(session) do
    session.id
    |> Sessions.list_events()
    |> Enum.filter(&(&1.type == "input_queued"))
    |> List.last()
  end

  defp send_message(view, text),
    do: view |> form("#message-form", message: %{body: text}) |> render_submit()

  test "each of Joseph's messages has a Reply button, and the user's have none", %{
    conn: conn,
    session: session
  } do
    question = say(session, "Run **tomorrow** at seven?")
    {:ok, _} = Coordinator.send_message("Maybe")

    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "button#messages-#{question}-reply[aria-label=Reply]")
    assert has_element?(view, "#messages-#{question}-reply .hero-arrow-uturn-left-micro")
    mine = last_queued(session).seq
    refute has_element?(view, "#messages-#{mine}-reply")
    refute has_element?(view, "#message-reply")
  end

  test "Reply puts the box in reply mode, and the message goes as a reply", %{
    conn: conn,
    session: session
  } do
    question = say(session, "Run **tomorrow** at seven?")
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#messages-#{question}-reply") |> render_click()

    assert has_element?(view, "#message-form #message-reply[phx-hook=ReplyLine]")
    assert has_element?(view, "#message-reply-text", "Replying to: Run tomorrow at seven?")
    assert has_element?(view, "#message-reply-cancel[aria-label='Cancel reply']")

    send_message(view, "Yes please")

    # What Joseph's agent is given begins with the server's line.
    assert last_input(session).body ==
             ~s(<joseph-reply-to message_id="#{question}">Run **tomorrow** at seven?</joseph-reply-to>\n\nYes please)

    # The box is an ordinary one again, and the reply shows its quote.
    refute has_element?(view, "#message-reply")
    reply = last_queued(session).seq
    quote = "#messages-#{reply}-reply-to"

    assert has_element?(
             view,
             ~s(a#{quote}[href="/history/#{session.conversation}?at=#{question}"][data-reply-to="messages-#{question}"]),
             "in reply to"
           )

    assert has_element?(view, "#{quote} q", "Run tomorrow at seven?")
    assert has_element?(view, "#messages-#{reply}", "Yes please")

    # It is still there after a reload, and on the History page.
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#{quote} q", "Run tomorrow at seven?")

    {:ok, history, _html} = live(conn, ~p"/history/#{session.conversation}")
    assert has_element?(history, "#{quote} q", "Run tomorrow at seven?")
    # The History page offers no Reply.
    refute has_element?(history, "#messages-#{question}-reply")
  end

  test "the × cancels the reply, and the message goes as an ordinary one", %{
    conn: conn,
    session: session
  } do
    question = say(session, "Run tomorrow?")
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#messages-#{question}-reply") |> render_click()
    assert has_element?(view, "#message-reply")

    view |> element("#message-reply-cancel") |> render_click()
    refute has_element?(view, "#message-reply")

    send_message(view, "Something else")
    assert last_input(session).body == "Something else"
    refute Map.has_key?(last_queued(session).payload, "reply_to")
    refute has_element?(view, "[id$=-reply-to]")
  end

  test "a second Reply replaces the first", %{conn: conn, session: session} do
    first = say(session, "First question")
    second = say(session, "Second question")
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#messages-#{first}-reply") |> render_click()
    view |> element("#messages-#{second}-reply") |> render_click()
    assert has_element?(view, "#message-reply-text", "Second question")

    send_message(view, "Yes")
    assert last_queued(session).payload["reply_to"]["message"] == second
  end

  test "a reply can be files alone", %{conn: conn, session: session} do
    question = say(session, "Send me the photo")
    {:ok, view, _html} = live(conn, ~p"/")

    view |> element("#messages-#{question}-reply") |> render_click()

    input =
      file_input(view, "#attach-form", :attachments, [
        %{name: "photo.png", content: "not really a png", type: "image/png"}
      ])

    render_upload(input, "photo.png")
    send_message(view, "  ")

    body = last_input(session).body

    assert String.starts_with?(
             body,
             ~s(<joseph-reply-to message_id="#{question}">Send me the photo</joseph-reply-to>\n\n<joseph-attachments)
           )

    assert last_queued(session).payload["reply_to"]["message"] == question
    refute has_element?(view, "#message-reply")
  end

  test "a message that is not one of Joseph's cannot be replied to", %{
    conn: conn,
    session: session
  } do
    {:ok, _} = Coordinator.send_message("Mine")
    mine = last_queued(session).seq
    {:ok, view, _html} = live(conn, ~p"/")

    render_hook(view, "reply", %{"key" => "question:#{session.id}:#{mine}"})
    refute has_element?(view, "#message-reply")
    render_hook(view, "reply", %{"key" => "question:nonsense"})
    refute has_element?(view, "#message-reply")
  end

  test "a reply in a topic view takes the topic of the message it answers", %{
    conn: conn,
    session: session
  } do
    question = say(session, "Run tomorrow?")
    [fitness] = Joseph.Topics.list(session.id)

    {:ok, view, _html} = live(conn, ~p"/?topic=#{fitness.id}")
    view |> element("#messages-#{question}-reply") |> render_click()
    send_message(view, "Yes")

    reply = last_queued(session).seq
    assert has_element?(view, "#messages-#{reply}", "Yes")

    assert %{^reply => [%{name: "Fitness", source: "reply"}]} =
             Joseph.Topics.of_messages(session.id, [reply])
  end
end
