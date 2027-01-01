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

  defp send_here(view, text) do
    view |> form("#message-form", message: %{body: text}) |> render_submit()
  end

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

    test "a message sent in a topic view shows there at once and is not filed under it", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      calendar = topic_id(coordinator, "Calendar")
      end_turn(coordinator)

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      send_here(view, "Book Tuesday")

      seq = seq_of(coordinator, "Book Tuesday")
      assert shown?(view, "Book Tuesday")
      assert Topics.of_messages(coordinator.id, [seq])[seq] == nil

      # Joseph is told which topic the user was reading, in a line only the
      # server writes; the conversation shows the text alone.
      event = Sessions.get_event(coordinator.id, seq)
      assert event.payload["body"] == "Book Tuesday\n\n<joseph-topic>Calendar</joseph-topic>"
      assert event.payload["text"] == "Book Tuesday"
      assert event.payload["topic"] == "Calendar"
      refute has_element?(view, "#messages-#{seq}", "joseph-topic")

      # Still unfiled after a reload, it still shows in the view it was sent in.
      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      assert shown?(view, "Book Tuesday")

      # Joseph's answer files it with its own topics.
      say(coordinator, "Booked for Tuesday.", ["Calendar"])

      assert [%{name: "Calendar", source: "joseph"}] =
               Topics.of_messages(coordinator.id, [seq])[seq]

      assert shown?(view, "Book Tuesday")
      assert shown?(view, "Booked for Tuesday.")
    end

    test "Joseph's answer filed elsewhere takes the message out of the view", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      calendar = topic_id(coordinator, "Calendar")
      end_turn(coordinator)

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      send_here(view, "Also, start the gym plan")
      assert shown?(view, "Also, start the gym plan")

      question = seq_of(coordinator, "Also, start the gym plan")
      say(coordinator, "Started the gym plan.", ["Fitness"])
      fitness = topic_id(coordinator, "Fitness")

      assert [%{name: "Fitness"}] = Topics.of_messages(coordinator.id, [question])[question]
      refute shown?(view, "Started the gym plan.")
      refute shown?(view, "Also, start the gym plan")
      assert has_element?(view, "#topic-picker-unseen")
      assert has_element?(view, "#topic-option-#{fitness}-news[data-news=true]")

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      refute shown?(view, "Started the gym plan.")
      refute shown?(view, "Also, start the gym plan")
    end

    test "Joseph's later messages about other work stay out of the view, live", %{
      conn: conn,
      coordinator: coordinator
    } do
      task = running_session(%{name: "gym plan", parent_id: coordinator.id})
      :ok = Topics.tag_task(task.id, ["Fitness"])
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      calendar = topic_id(coordinator, "Calendar")
      end_turn(coordinator)

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      send_here(view, "Is Friday free?")
      question = seq_of(coordinator, "Is Friday free?")
      say(coordinator, "Friday is free.", ["Calendar"])

      # Still in the same turn, Joseph passes on news of other work: one
      # message with topics of its own and one about a task.
      say(coordinator, "The shop has opened.", ["Errands"])
      say(coordinator, "The gym plan is done.", nil, [task.id])

      assert shown?(view, "Is Friday free?")
      assert shown?(view, "Friday is free.")
      refute shown?(view, "The shop has opened.")
      refute shown?(view, "The gym plan is done.")

      # The question stays where its answer filed it.
      assert [%{name: "Calendar"}] = Topics.of_messages(coordinator.id, [question])[question]
      assert has_element?(view, "#topic-picker-unseen")
    end

    test "unseen messages in other topics put a dot on the button until seen", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      say(coordinator, "Plan.", ["Topic filter"])
      say(coordinator, "Run.", ["Fitness"])
      calendar = topic_id(coordinator, "Calendar")
      filter = topic_id(coordinator, "Topic filter")
      fitness = topic_id(coordinator, "Fitness")

      # Nothing in All topics.
      {:ok, view, _html} = live(conn, ~p"/")
      say(coordinator, "Seen in All topics.", ["Topic filter"])
      refute has_element?(view, "#topic-picker-unseen")

      view |> element("#topic-option-#{calendar}") |> render_click()
      refute has_element?(view, "#topic-picker-unseen")

      assert has_element?(
               view,
               "#topic-picker-toggle[aria-label='Topic: Calendar. Choose a topic']"
             )

      # A message in this topic lights nothing.
      say(coordinator, "Tuesday is booked.", ["Calendar"])
      refute has_element?(view, "#topic-picker-unseen")

      say(coordinator, "The filter is built.", ["Topic filter"])
      say(coordinator, "Ran five miles.", ["Fitness"])
      refute shown?(view, "The filter is built.")
      assert has_element?(view, "#topic-picker-unseen")

      assert has_element?(
               view,
               "#topic-picker-toggle[aria-label='Topic: Calendar, new messages in other topics. Choose a topic']"
             )

      assert has_element?(view, "#topic-option-#{filter}-news[data-news=true]")
      assert has_element?(view, "#topic-option-#{fitness}-news[data-news=true]")
      assert has_element?(view, "#topic-option-#{calendar}-news[data-news=false]")

      # Choosing one of the topics sees its messages; the other still waits.
      view |> element("#topic-option-#{filter}") |> render_click()
      assert shown?(view, "The filter is built.")
      assert has_element?(view, "#topic-option-#{filter}-news[data-news=false]")
      assert has_element?(view, "#topic-option-#{fitness}-news[data-news=true]")
      assert has_element?(view, "#topic-picker-unseen")

      view |> element("#topic-option-#{fitness}") |> render_click()
      refute has_element?(view, "#topic-picker-unseen")

      # All topics sees everything.
      say(coordinator, "Wednesday too.", ["Calendar"])
      assert has_element?(view, "#topic-picker-unseen")
      view |> element("#topic-option-all") |> render_click()
      refute has_element?(view, "#topic-picker-unseen")
      assert has_element?(view, "#topic-option-#{calendar}-news[data-news=false]")
    end

    test "a message with no topic yet is unseen until it is filed", %{
      conn: conn,
      coordinator: coordinator
    } do
      say(coordinator, "Your calendar is clear.", ["Calendar"])
      say(coordinator, "Run.", ["Fitness"])
      calendar = topic_id(coordinator, "Calendar")
      fitness = topic_id(coordinator, "Fitness")
      end_turn(coordinator)

      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")

      # Sent from another device in All topics: no topic yet.
      user_says(coordinator, "How far did I run?")
      refute shown?(view, "How far did I run?")
      assert has_element?(view, "#topic-picker-unseen")
      refute has_element?(view, "#topic-option-#{fitness}-news[data-news=true]")

      # Filed elsewhere, the dot moves to that topic.
      say(coordinator, "Five miles.", ["Fitness"])
      assert has_element?(view, "#topic-option-#{fitness}-news[data-news=true]")
      end_turn(coordinator)

      view |> element("#topic-option-#{fitness}") |> render_click()
      refute has_element?(view, "#topic-picker-unseen")
      view |> element("#topic-option-#{calendar}") |> render_click()

      # Filed under the topic in view, it comes in and is seen.
      user_says(coordinator, "Is Friday free?")
      assert has_element?(view, "#topic-picker-unseen")
      say(coordinator, "Friday is free.", ["Calendar"])
      assert shown?(view, "Is Friday free?")
      refute has_element?(view, "#topic-picker-unseen")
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

  describe "sorting the conversation" do
    test "happens on its own: the picker has no button for it", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, "#topic-picker-panel")
      refute has_element?(view, "#topic-backfill")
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

      {:ok, _view, _html} = live(conn, ~p"/?topic=#{calendar}")

      session = create_session(%{name: "done"})
      {:ok, _} = Sessions.cancel(session.id)
      {:ok, view, _html} = live(conn, ~p"/?topic=#{calendar}")
      view |> element("#tasks-group-finished-toggle") |> render_click()
      assert_patch(view, ~p"/?collapsed=finished&topic=#{calendar}")
    end
  end
end
