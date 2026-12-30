defmodule JosephWeb.DashboardReactionsTest do
  # Emoji reactions in the conversation: Joseph's on a message from the
  # user, and the user's choice among the ones Joseph offers.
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

  defp joseph(session), do: Sessions.get_session(session.id)

  # How many messages the conversation shows.
  defp bubbles(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#messages > [id^=messages-]:not(#messages-empty)")
    |> Enum.count()
  end

  defp seq(session, type) do
    session.id
    |> Sessions.list_events()
    |> Enum.filter(&(&1.type == type))
    |> List.last()
    |> Map.fetch!(:seq)
  end

  defp ask(session, options \\ [%{"emoji" => "👍", "label" => "Yes"}, "👎"]) do
    {:ok, event} = Tasks.notify_user(joseph(session), "Merge pull request #31?", nil, options)
    event.seq
  end

  describe "Joseph's reaction to a message from the user" do
    test "appears on the message as it is made, with nothing else", %{
      conn: conn,
      session: session
    } do
      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> form("#message-form", message: %{body: "Archive the finished tasks"})
      |> render_submit()

      message = "#messages-#{seq(session, "input_queued")}"
      assert has_element?(view, message, "Archive the finished tasks")
      refute has_element?(view, "#{message}-reaction")

      {:ok, _} = Reactions.react_to_user(joseph(session), "👍")

      # A chip on the bubble, with words for a screen reader, in the emoji font.
      assert has_element?(view, "#{message} #{message}-reaction[title='Joseph reacted with 👍']")
      assert has_element?(view, "#{message}-reaction .sr-only", "Joseph reacted with")
      assert has_element?(view, "#{message}-reaction .emoji", "👍")

      # The turn ends with what Joseph wrote in its terminal. The reaction
      # was its answer, so the user is shown no message.
      :ok = Sessions.signal(session.id, "turn_ended", %{"last_assistant_message" => "Reacted."})

      assert bubbles(view) == 1

      refute render(view) =~ "Reacted."
    end

    test "is still there after a reload, and the latest one counts", %{
      conn: conn,
      session: session
    } do
      {:ok, _} = Coordinator.send_message("Thanks")
      {:ok, _} = Reactions.react_to_user(joseph(session), "👍")
      {:ok, _} = Reactions.react_to_user(joseph(session), "🙏")

      {:ok, view, _html} = live(conn, ~p"/")
      message = "#messages-#{seq(session, "input_queued")}"

      assert has_element?(view, "#{message}-reaction .emoji", "🙏")
      refute has_element?(view, "#{message}-reaction .emoji", "👍")
    end

    test "a message without one has no chip", %{conn: conn, session: session} do
      {:ok, _} = Coordinator.send_message("Thanks")
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "#messages-#{seq(session, "input_queued")}", "Thanks")
      refute has_element?(view, "[id$=-reaction]")
    end
  end

  describe "the reactions Joseph offers" do
    test "are shown as buttons under the message, and only those", %{conn: conn, session: session} do
      {:ok, view, _html} = live(conn, ~p"/")
      question = ask(session)
      options = "#messages-#{question}-reactions"

      assert has_element?(view, "#{options}[role=group][aria-label='Answer with a reaction']")

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#{options} button")
             |> Enum.count() == 2

      # One option has a label, so the buttons sit in the bubble under the
      # text and the label is there to read, with no tooltip. A button has
      # one name a screen reader can say: the emoji and the label.
      assert has_element?(view, "#{options}[data-labelled=true]")

      assert has_element?(
               view,
               "button#{options}-0[aria-label='👍 Yes'][aria-pressed=false]:not([disabled]):not([title]) .emoji",
               "👍"
             )

      assert has_element?(view, "button#{options}-0 #{options}-0-label", "Yes")

      # One without a label is the emoji alone.
      assert has_element?(
               view,
               "button#{options}-1[aria-label='👎'][aria-pressed=false]:not([title]) .emoji",
               "👎"
             )

      refute has_element?(view, "#{options}-1-label")

      refute has_element?(view, "#{options}-answer")
    end

    test "with no labels are emoji on the bubble's corner, with tooltips", %{
      conn: conn,
      session: session
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      question = ask(session, ["👍", "👎"])
      options = "#messages-#{question}-reactions"

      assert has_element?(view, "#{options}[data-labelled=false]")
      assert has_element?(view, "button#{options}-0[aria-label='👍'][title='Answer with 👍']")
      assert has_element?(view, "button#{options}-1[aria-label='👎'][title='Answer with 👎']")
      refute has_element?(view, "#{options} .reaction-label")
    end

    test "show every label, in the order given", %{conn: conn, session: session} do
      {:ok, view, _html} = live(conn, ~p"/")

      question =
        ask(session, [
          %{"emoji" => "🚀", "label" => "Merge and deploy #60 now"},
          %{"emoji" => "⏳", "label" => "Wait for review"},
          %{"emoji" => "🛑", "label" => "Close it"}
        ])

      options = "#messages-#{question}-reactions"

      labels =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#{options} .reaction-label")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

      assert labels == ["Merge and deploy #60 now", "Wait for review", "Close it"]

      assert has_element?(
               view,
               "button#{options}-0[aria-label='🚀 Merge and deploy #60 now']"
             )
    end

    test "a message without options offers none", %{conn: conn, session: session} do
      {:ok, view, _html} = live(conn, ~p"/")
      {:ok, plain} = Tasks.notify_user(joseph(session), "Done.")

      assert has_element?(view, "#messages-#{plain.seq}", "Done.")
      refute has_element?(view, "#messages button[phx-click=react]")
    end

    test "tapping one sends it to Joseph and marks it as the answer", %{
      conn: conn,
      session: session,
      device: device
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      question = ask(session)
      options = "#messages-#{question}-reactions"

      view |> element("#{options}-0") |> render_click()

      # Joseph gets it as an input from the user that names the emoji and
      # the message.
      assert [input] = Sessions.list_inputs(session.id)
      assert input.sender == "user"
      assert input.device == device.id

      assert Jason.decode!(input.body) == %{
               "type" => "user_reaction",
               "emoji" => "👍",
               "label" => "Yes",
               "message_id" => question,
               "message" => "Merge pull request #31?"
             }

      # The choice is marked, the other is greyed, and neither can be pressed.
      assert has_element?(view, "#{options}[aria-label='Your answer']")

      assert has_element?(
               view,
               "button#{options}-0[aria-pressed=true][disabled][data-state=chosen]"
             )

      assert has_element?(
               view,
               "button#{options}-1[aria-pressed=false][disabled][data-state=off]"
             )

      assert has_element?(view, "#{options}-answer[role=status]", "You answered 👍 Yes.")

      # The chosen option still shows its label.
      assert has_element?(view, "button#{options}-0[data-state=chosen] #{options}-0-label", "Yes")

      # It is no message of the user's: the conversation still has one bubble.
      assert bubbles(view) == 1

      refute render(view) =~ "user_reaction"

      # After a reload it is as it was.
      {:ok, again, _html} = live(conn, ~p"/")

      assert has_element?(
               again,
               "button#{options}-0[aria-pressed=true][disabled][data-state=chosen]"
             )

      assert has_element?(again, "button#{options}-1[aria-pressed=false][disabled]")
      assert has_element?(again, "#{options}-answer", "You answered 👍 Yes.")
      refute render(again) =~ "user_reaction"
    end

    test "a choice made on another device shows here", %{conn: conn, session: session} do
      {:ok, view, _html} = live(conn, ~p"/")
      question = ask(session)

      {:ok, _} = Reactions.choose(joseph(session), question, "👎", %{device: "another"})

      assert has_element?(
               view,
               "button#messages-#{question}-reactions-1[aria-pressed=true][disabled]"
             )

      assert has_element?(view, "#messages-#{question}-reactions-answer", "You answered 👎.")
    end

    test "an emoji that was not offered cannot be sent by a request made by hand", %{
      conn: conn,
      session: session
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      question = ask(session)
      {:ok, plain} = Tasks.notify_user(joseph(session), "Done.")

      for params <- [
            %{"message" => "#{question}", "emoji" => "🎉"},
            %{"message" => "#{question}", "emoji" => "yes"},
            %{"message" => "#{plain.seq}", "emoji" => "👍"},
            %{"message" => "999", "emoji" => "👍"},
            %{"message" => "nonsense", "emoji" => "👍"},
            %{"message" => question, "emoji" => "👍"},
            %{"emoji" => "👍"},
            %{}
          ] do
        html = render_hook(view, "react", params)
        assert html =~ "not one of the choices"
      end

      assert Sessions.list_inputs(session.id) == []

      assert has_element?(
               view,
               "button#messages-#{question}-reactions-0[aria-pressed=false]:not([disabled])"
             )
    end

    test "a second answer made by hand is refused", %{conn: conn, session: session} do
      {:ok, view, _html} = live(conn, ~p"/")
      question = ask(session)

      view |> element("#messages-#{question}-reactions-0") |> render_click()
      html = render_hook(view, "react", %{"message" => "#{question}", "emoji" => "👎"})

      assert html =~ "You have answered this already: 👍"
      assert [_] = Sessions.list_inputs(session.id)
      assert has_element?(view, "button#messages-#{question}-reactions-0[aria-pressed=true]")
    end

    test "the options stay after the user answers in words", %{conn: conn, session: session} do
      {:ok, view, _html} = live(conn, ~p"/")
      question = ask(session)

      view |> form("#message-form", message: %{body: "Not yet"}) |> render_submit()
      assert has_element?(view, "button#messages-#{question}-reactions-0:not([disabled])")
    end
  end

  test "Joseph's log names both kinds of reaction", %{conn: conn, session: session} do
    {:ok, _} = Coordinator.send_message("Archive the finished tasks")
    {:ok, _} = Reactions.react_to_user(joseph(session), "👍")
    {:ok, _} = Reactions.choose(joseph(session), ask(session), "👍")

    {:ok, _view, html} = live(conn, ~p"/sessions/#{session.id}")

    assert html =~ "Reacted to the user&#39;s message"
    assert html =~ "👍 on: Archive the finished tasks"
    assert html =~ "Reaction from the user"
  end
end
