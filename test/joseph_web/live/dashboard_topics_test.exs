defmodule JosephWeb.DashboardTopicsTest do
  # The topic picker beside the Joseph icon, and the conversation filtered
  # by a topic (`?topic=<id>`).
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Coordinator
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Topics

  setup do
    stop_sessions_on_exit()
    {:ok, coordinator} = Coordinator.ensure_started()
    :ok = Sessions.signal(coordinator.id, "ready")
    %{coordinator: coordinator}
  end

  defp joseph(coordinator), do: Sessions.get_session(coordinator.id)

  defp say(coordinator, text, topics, about \\ nil) do
    {:ok, event} = Tasks.notify_user(joseph(coordinator), text, about, nil, topics)
    event.seq
  end

  defp user_says(coordinator, text) do
    {:ok, _} = Coordinator.send_message(text)
    seq_of(coordinator, text)
  end

  defp seq_of(coordinator, text) do
    Enum.find_value(Sessions.list_events(coordinator.id), fn
      %{type: "input_queued", seq: seq, payload: %{"body" => ^text}} -> seq
      %{type: "input_queued", seq: seq, payload: %{"text" => ^text}} -> seq
      _ -> nil
    end)
  end

  defp end_turn(coordinator), do: :ok = Sessions.signal(coordinator.id, "turn_ended")

  defp topic_id(coordinator, name),
    do: Enum.find_value(Topics.list(coordinator.id), &(&1.name == name && &1.id))

  defp shown?(view, text), do: has_element?(view, "#messages > div", text)

  # The ids of the messages shown, in order.
  defp shown_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#messages > [id^=messages-]:not(#messages-empty)")
    |> Enum.map(&(&1 |> LazyHTML.attribute("id") |> hd()))
  end

  defp href(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("href")
    |> hd()
  end

  defp query(path),
    do: path |> URI.parse() |> Map.get(:query) |> Kernel.||("") |> URI.decode_query()

  describe "the picker" do
    test "lists the conversation's topics, the most recent first, with counts", %{
      conn: conn,
      coordinator: coordinator
    } do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#topic-picker-current", "All topics")
      assert has_element?(view, "#topic-picker-empty")

      say(coordinator, "Your calendar is clear.", ["Calendar"])
      say(coordinator, "The filter is planned.", ["Topic filter"])
      say(coordinator, "And built.", ["Topic filter"])

      calendar = topic_id(coordinator, "Calendar")
      filter = topic_id(coordinator, "Topic filter")

      refute has_element?(view, "#topic-picker-empty")
      assert has_element?(view, "#topic-option-all[aria-selected=true]")
      assert has_element?(view, "#topic-option-#{filter}", "2")
      assert has_element?(view, "#topic-option-#{calendar}", "1")

      options =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#topic-picker [role=option]")
        |> Enum.map(&(&1 |> LazyHTML.attribute("id") |> hd()))

      assert options == ["topic-option-all", "topic-option-#{filter}", "topic-option-#{calendar}"]
    end

    test "its button is in the header", %{conn: conn, coordinator: coordinator} do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#topic-picker-toggle")
      assert coordinator
    end
  end

  describe "filtering by a topic" do
    test "shows the user's messages and Joseph's filed under it", %{
      conn: conn,
      coordinator: coordinator
    } do
      user_says(coordinator, "How is my calendar?")
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      end_turn(coordinator)
      user_says(coordinator, "Plan the topic filter")
      say(coordinator, "Here is the plan.", ["Topic filter"])

      {:ok, view, _html} = live(conn, ~p"/")
      calendar = topic_id(coordinator, "Calendar")

      view |> element("#topic-option-#{calendar}") |> render_click()
      assert_patch(view, ~p"/?topic=#{calendar}")

      assert shown?(view, "How is my calendar?")
      assert shown?(view, "Your calendar is clear.")
      refute shown?(view, "Plan the topic filter")
      refute shown?(view, "Here is the plan.")
      assert has_element?(view, "#topic-picker-current", "Calendar")
      # The one control, in the toolbar, shows the solid tag.
      assert has_element?(view, "#conversation-top #topic-picker-toggle .hero-tag-solid")
      assert has_element?(view, "#topic-option-#{calendar}[aria-selected=true]")
      assert has_element?(view, "#conversation-filter-status", "2 messages in the topic Calendar")

      view |> element("#topic-option-all") |> render_click()
      assert_patch(view, ~p"/")
      assert shown?(view, "Here is the plan.")
      refute has_element?(view, "#topic-filter")
      assert has_element?(view, "#conversation-top #topic-picker-toggle .app-tags")
      refute has_element?(view, "#topic-picker-toggle .hero-tag-solid")
    end

    test "comes back from the address, and an unknown topic is dropped", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      say(coordinator, "Plan.", ["Topic filter"])
      calendar = topic_id(coordinator, "Calendar")

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      assert shown?(view, "Your calendar is clear.")
      refute shown?(view, "Plan.")

      assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/?topic=999999")
      assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/?topic=nonsense")
    end

    test "a topic of an earlier conversation is not one of this one's", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Old.", ["Old topic"])
      old = topic_id(coordinator, "Old topic")
      {:ok, _next} = Coordinator.restart()

      assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/?topic=#{old}")
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#topic-picker-empty")
    end

    test "a message sent in a topic view is filed under it and shown there", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      calendar = topic_id(coordinator, "Calendar")
      end_turn(coordinator)

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")

      view
      |> form("#message-form", message: %{body: "Book Tuesday"})
      |> render_submit()

      seq = seq_of(coordinator, "Book Tuesday")
      assert shown?(view, "Book Tuesday")

      assert [%{name: "Calendar", source: "view"}] =
               Topics.of_messages(coordinator.id, [seq])[seq]

      # Joseph is told which topic the user was reading, in a line only the
      # server writes; the conversation shows the text alone.
      event = Sessions.get_event(coordinator.id, seq)
      assert event.payload["body"] == "Book Tuesday\n\n<joseph-topic>Calendar</joseph-topic>"
      assert event.payload["text"] == "Book Tuesday"
      assert event.payload["topic"] == "Calendar"
      refute has_element?(view, "#messages-#{seq}", "joseph-topic")
    end

    test "Joseph's answer filed elsewhere stays in the view, saying where it went", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      calendar = topic_id(coordinator, "Calendar")
      end_turn(coordinator)

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")

      view
      |> form("#message-form", message: %{body: "Also, start the gym plan"})
      |> render_submit()

      question = seq_of(coordinator, "Also, start the gym plan")
      answer = say(coordinator, "Started the gym plan.", ["Fitness"])

      assert shown?(view, "Started the gym plan.")
      assert has_element?(view, "#messages-#{answer}-elsewhere", "Filed under Fitness")
      assert has_element?(view, "#messages-#{question}-elsewhere", "Filed under Fitness")

      # And it survives a reload.
      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      assert shown?(view, "Started the gym plan.")
      assert shown?(view, "Also, start the gym plan")
    end

    test "news in other topics is counted on the button and marked in the list", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      say(coordinator, "Plan.", ["Topic filter"])
      calendar = topic_id(coordinator, "Calendar")
      filter = topic_id(coordinator, "Topic filter")

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      refute has_element?(view, "#topic-picker-hidden")

      say(coordinator, "The filter is built.", ["Topic filter"])

      refute shown?(view, "The filter is built.")
      assert has_element?(view, "#topic-picker-hidden", "1")
      assert has_element?(view, "#topic-option-#{filter}-news[data-news=true]")

      view |> element("#topic-option-#{filter}") |> render_click()
      assert has_element?(view, "#topic-option-#{filter}-news[data-news=false]")
      assert shown?(view, "The filter is built.")
    end

    test "a message gains its topic later, and the view takes it in, before its answer", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      calendar = topic_id(coordinator, "Calendar")
      end_turn(coordinator)

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")

      # Sent from another device, with no topic in view.
      question = user_says(coordinator, "Is Friday free?")
      refute shown?(view, "Is Friday free?")

      answer = say(coordinator, "Friday is free.", ["Calendar"])
      assert shown?(view, "Is Friday free?")
      assert Enum.take(shown_ids(view), -2) == ["messages-#{question}", "messages-#{answer}"]
    end

    test "a message taken out of the topic leaves the view", %{
      conn: conn,
      coordinator: coordinator
    } do
      seq = user_says(coordinator, "Hello?")
      later = DateTime.add(DateTime.utc_now(), Topics.grace() + 1_000, :millisecond)
      assert Topics.settle(later) == [seq]
      general = topic_id(coordinator, "General")

      {:ok, view, _html} = live(conn, ~p"/?topic=#{general}")
      assert shown?(view, "Hello?")

      say(coordinator, "Hello there.", ["Greetings"])
      refute shown?(view, "Hello?")
      assert has_element?(view, "#messages-empty-topic")

      view |> element("#messages-empty-topic-clear") |> render_click()
      assert_patch(view, ~p"/")
    end

    test "a reset clears the topic filter", %{conn: conn, coordinator: coordinator} do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      calendar = topic_id(coordinator, "Calendar")

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      {:ok, _next} = Coordinator.restart()

      assert_patch(view, ~p"/")
      assert has_element?(view, "#topic-picker-current", "All topics")
      assert has_element?(view, "#topic-picker-empty")
    end
  end

  describe "the drift check" do
    setup %{coordinator: coordinator} do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      say(coordinator, "The filter is planned.", ["Topic filter"])
      end_turn(coordinator)

      %{
        calendar: topic_id(coordinator, "Calendar"),
        filter: topic_id(coordinator, "Topic filter")
      }
    end

    defp send_here(view, text) do
      view |> form("#message-form", message: %{body: text}) |> render_submit()
    end

    # What the quick guess (Joseph.Topics.Classifier) writes.
    defp guessed(coordinator, seq, topics, in_view, sure \\ true) do
      {:ok, _} =
        Sessions.append_event(coordinator.id, %{
          type: "topic_guessed",
          payload: %{seq: seq, topics: topics, sure: sure, in_view: in_view, by: "words"}
        })
    end

    test "a sure guess of another topic offers to switch to it", %{
      conn: conn,
      coordinator: coordinator,
      calendar: calendar,
      filter: filter
    } do
      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      send_here(view, "How is the topic filter coming along?")
      seq = seq_of(coordinator, "How is the topic filter coming along?")
      refute has_element?(view, "#topic-drift")

      guessed(coordinator, seq, ["Topic filter"], "Calendar")
      assert has_element?(view, "#topic-drift-text", "sounds like Topic filter")

      view |> element("#topic-drift-switch") |> render_click()
      assert_patch(view, ~p"/?topic=#{filter}")
      refute has_element?(view, "#topic-drift")
      assert shown?(view, "How is the topic filter coming along?")

      assert [%{name: "Topic filter", source: "user"}] =
               Topics.of_messages(coordinator.id, [seq])[seq]
    end

    test "a guess of none offers all topics, and Keep here files it and quiets the topic", %{
      conn: conn,
      coordinator: coordinator,
      calendar: calendar
    } do
      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      send_here(view, "Order more coffee beans please")
      seq = seq_of(coordinator, "Order more coffee beans please")

      guessed(coordinator, seq, [], "Calendar")
      assert has_element?(view, "#topic-drift-text", "doesn't sound like Calendar")
      refute has_element?(view, "#topic-drift-switch")

      view |> element("#topic-drift-keep") |> render_click()
      refute has_element?(view, "#topic-drift")
      assert has_element?(view, "#topic-drift-status", "Kept in Calendar")

      assert [%{name: "Calendar", source: "user"}] =
               Topics.of_messages(coordinator.id, [seq])[seq]

      # Quiet in this topic for a while.
      send_here(view, "And some oat milk as well")
      guessed(coordinator, seq_of(coordinator, "And some oat milk as well"), [], "Calendar")
      refute has_element?(view, "#topic-drift")
    end

    test "Joseph's answer filing the message elsewhere offers to switch", %{
      conn: conn,
      coordinator: coordinator,
      calendar: calendar
    } do
      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      send_here(view, "Please start the gym plan today")
      say(coordinator, "Started the gym plan.", ["Fitness"])

      assert has_element?(view, "#topic-drift-text", "sounds like Fitness")
      view |> element("#topic-drift-all") |> render_click()
      assert_patch(view, ~p"/")
      refute has_element?(view, "#topic-drift")
    end

    test "says nothing for a short message, an unsure guess, or the topic in view", %{
      conn: conn,
      coordinator: coordinator,
      calendar: calendar
    } do
      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")

      send_here(view, "ok, the filter")
      guessed(coordinator, seq_of(coordinator, "ok, the filter"), ["Topic filter"], "Calendar")
      refute has_element?(view, "#topic-drift")

      send_here(view, "maybe the topic filter instead")
      seq = seq_of(coordinator, "maybe the topic filter instead")
      guessed(coordinator, seq, ["Topic filter"], "Calendar", false)
      refute has_element?(view, "#topic-drift")

      send_here(view, "is my calendar free on Friday")

      guessed(
        coordinator,
        seq_of(coordinator, "is my calendar free on Friday"),
        ["Calendar"],
        "Calendar"
      )

      refute has_element?(view, "#topic-drift")
    end

    test "goes when the user sends again, and never comes twice for a message", %{
      conn: conn,
      coordinator: coordinator,
      calendar: calendar
    } do
      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      send_here(view, "How is the topic filter coming along?")
      seq = seq_of(coordinator, "How is the topic filter coming along?")
      guessed(coordinator, seq, ["Topic filter"], "Calendar")
      assert has_element?(view, "#topic-drift")

      send_here(view, "Never mind that")
      refute has_element?(view, "#topic-drift")

      say(coordinator, "The filter is nearly done.", ["Topic filter"])
      refute has_element?(view, "#topic-drift")
    end
  end

  describe "sorting the conversation" do
    test "the button asks Joseph to file the messages that have no topic", %{
      conn: conn,
      coordinator: coordinator
    } do
      seq = user_says(coordinator, "Hello there, how are things?")
      end_turn(coordinator)

      {:ok, view, _html} = live(conn, ~p"/")
      view |> element("#topic-backfill") |> render_click()
      assert has_element?(view, "#topic-backfill-status", "Asked Joseph to sort 1 message")

      assert Enum.any?(Sessions.list_events(coordinator.id), fn
               %{type: "input_queued", sender: "server", payload: %{"body" => body}} ->
                 body =~ "topic_backfill"

               _ ->
                 false
             end)

      # Joseph files it with tag_messages.
      {:ok, _} =
        Topics.Backfill.tag(joseph(coordinator), [%{"seq" => seq, "topics" => ["Greetings"]}])

      view |> element("#topic-backfill") |> render_click()
      assert has_element?(view, "#topic-backfill-status", "Every message has a topic already")
    end
  end

  describe "with the task filter" do
    test "the two are one or the other", %{conn: conn, coordinator: coordinator} do
      task = running_session(%{name: "gym plan", parent_id: coordinator.id})
      say(coordinator, "Started.", ["Fitness"], [task.id])
      fitness = topic_id(coordinator, "Fitness")

      {:ok, view, _html} = live(conn, ~p"/?topic=#{fitness}")
      # The card's filter link drops the topic.
      assert query(href(view, "#task-#{task.id}-link")) == %{"task" => task.id}

      view |> element("#task-#{task.id}-link") |> render_click()
      assert_patch(view, ~p"/?task=#{task.id}")
      assert has_element?(view, "#topic-picker-current", "Task: gym plan")
      assert has_element?(view, "#topic-option-all", "clear the task")
      # A topic's link drops the task.
      assert query(href(view, "#topic-option-#{fitness}")) == %{"topic" => "#{fitness}"}

      # Both in the address: the topic stays.
      to = "/?topic=#{fitness}"

      assert {:error, {:live_redirect, %{to: ^to}}} =
               live(conn, ~p"/?topic=#{fitness}&task=#{task.id}")
    end

    test "paging, the search and archived tasks keep the topic", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      calendar = topic_id(coordinator, "Calendar")

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")

      assert query(href(view, "#toggle-archived")) == %{
               "archived" => "1",
               "topic" => "#{calendar}"
             }
    end
  end
end
