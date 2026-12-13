defmodule JosephWeb.TopicColoursTest do
  # Messages and task cards in the colour of their topic (Joseph.Topics).
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest
  import Joseph.SessionHelpers

  alias Joseph.Coordinator
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Topics
  alias JosephWeb.JosephComponents

  setup do
    stop_sessions_on_exit()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    {:ok, coordinator} = Coordinator.ensure_started()
    :ok = Sessions.signal(coordinator.id, "ready")
    %{coordinator: Sessions.get_session(coordinator.id)}
  end

  defp say(coordinator, text, topics, about \\ nil) do
    {:ok, event} =
      Tasks.notify_user(Sessions.get_session(coordinator.id), text, about, nil, topics)

    event.seq
  end

  defp user_says(coordinator, text) do
    {:ok, _} = Coordinator.send_message(text)

    Enum.find_value(Sessions.list_events(coordinator.id), fn
      %{type: "input_queued", seq: seq, payload: %{"body" => ^text}} -> seq
      %{type: "input_queued", seq: seq, payload: %{"text" => ^text}} -> seq
      _ -> nil
    end)
  end

  defp end_turn(coordinator), do: :ok = Sessions.signal(coordinator.id, "turn_ended")

  defp bar(colour), do: "--topic-bar: var(--topic-#{colour})"

  defp topic_id(coordinator, name),
    do: Enum.find_value(Topics.list(coordinator.id), &(&1.name == name && &1.id))

  describe "messages" do
    test "Joseph's take their first topic's colour, with the topics named above",
         %{conn: conn, coordinator: coordinator} do
      calendar = say(coordinator, "Your calendar is clear.", ["Calendar"])
      both = say(coordinator, "Mail about the calendar.", ["Mail", "Calendar"])
      general = say(coordinator, "Hello.", nil)

      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(
               view,
               ~s(#messages-#{calendar} .topic-bar.topic-bar-end[data-colour="1"][style="#{bar(1)}"])
             )

      assert has_element?(view, ~s(#messages-#{calendar}-topics [data-topic="Calendar"]))

      # Several topics: the first one's colour, and every name.
      assert has_element?(view, ~s(#messages-#{both} .topic-bar[style="#{bar(2)}"]))
      assert has_element?(view, ~s(#messages-#{both}-topics [data-topic="Mail"][data-colour="2"]))
      assert has_element?(view, ~s(#messages-#{both}-topics [data-topic="Calendar"]))

      # General alone is the neutral grey, which needs no style, with no names.
      assert has_element?(
               view,
               ~s|#messages-#{general} .topic-bar:not([style*=topic]):not([data-colour])|
             )

      refute has_element?(view, "#messages-#{general}-topics")
    end

    test "the user's take the colour of Joseph's answer on their left edge, live",
         %{conn: conn, coordinator: coordinator} do
      say(coordinator, "Calendar first.", ["Calendar"])
      {:ok, view, _html} = live(conn, ~p"/")

      question = user_says(coordinator, "What about mail?")

      # Not filed yet: no edge on the accent.
      assert has_element?(view, "#messages-#{question} .glass-accent-fill:not(.topic-bar)")

      say(coordinator, "Mail is quiet.", ["Mail"])

      assert has_element?(
               view,
               ~s(#messages-#{question} .glass-accent-fill.topic-bar.topic-bar-on-accent[style="#{bar(2)}"])
             )

      # The user's own message names no topics above its text.
      refute has_element?(view, "#messages-#{question}-topics")
    end

    test "a merge recolours the messages it moves, and a rename the names",
         %{conn: conn, coordinator: coordinator} do
      diary = say(coordinator, "Diary.", ["Diary"])
      calendar = say(coordinator, "Calendar.", ["Calendar"])
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, ~s(#messages-#{calendar} .topic-bar[style="#{bar(2)}"]))

      {:ok, _} = Topics.rename(Sessions.get_session(coordinator.id), "Calendar", "Diary")
      assert has_element?(view, ~s(#messages-#{calendar} .topic-bar[style="#{bar(1)}"]))
      assert has_element?(view, ~s(#messages-#{calendar}-topics [data-topic="Diary"]))

      {:ok, _} = Topics.rename(Sessions.get_session(coordinator.id), "Diary", "Journal")
      assert has_element?(view, ~s(#messages-#{diary} .topic-bar[style="#{bar(1)}"]))
      assert has_element?(view, ~s(#messages-#{diary}-topics [data-topic="Journal"]))
    end

    test "a filing colours the user's message as it files it",
         %{conn: conn, coordinator: coordinator} do
      say(coordinator, "Calendar.", ["Calendar"])
      {:ok, view, _html} = live(conn, ~p"/")
      seq = user_says(coordinator, "Is Friday free?")

      {:ok, _} =
        Sessions.append_event(coordinator.id, %{
          type: "topics_set",
          payload: %{files: [%{seq: seq, topics: ["Calendar"], source: "joseph"}]}
        })

      assert has_element?(view, ~s(#messages-#{seq} .topic-bar[style="#{bar(1)}"]))
    end

    test "under a topic, the names above Joseph's messages are left out",
         %{conn: conn, coordinator: coordinator} do
      seq = say(coordinator, "Calendar.", ["Calendar"])
      {:ok, view, _html} = live(conn, ~p"/?topic=#{topic_id(coordinator, "Calendar")}")

      assert has_element?(view, ~s(#messages-#{seq} .topic-bar[style="#{bar(1)}"]))
      refute has_element?(view, "#messages-#{seq}-topics")
    end
  end

  describe "tasks" do
    test "a card takes its task's first topic's colour, and follows it live",
         %{conn: conn, coordinator: coordinator} do
      say(coordinator, "Calendar.", ["Calendar"])
      task = running_session(%{parent_id: coordinator.id, name: "Book it"})
      loose = running_session(%{parent_id: coordinator.id, name: "Loose"})
      :ok = Topics.tag_task(task.id, ["Fitness", "Calendar"])

      {:ok, view, _html} = live(conn, ~p"/")

      # Fitness is a topic of no message yet, so Calendar gives the colour.
      assert has_element?(view, ~s(#task-#{task.id}.topic-bar[style="#{bar(1)}"]))
      assert has_element?(view, ~s(#task-#{task.id}[title="Topics: Fitness, Calendar"]))
      assert has_element?(view, ~s(#task-#{task.id}-topics [data-topic="Calendar"]))
      assert has_element?(view, ~s|#task-#{loose.id}.topic-bar:not([style*=topic])|)
      refute has_element?(view, "#task-#{loose.id}-topics")

      # A message makes Fitness, which is first.
      say(coordinator, "Fitness.", ["Fitness"])
      assert has_element?(view, ~s(#task-#{task.id}.topic-bar[style="#{bar(2)}"]))

      # A message about the loose task gives it its topics.
      say(coordinator, "Loose is about mail.", ["Mail"], [loose.id])
      assert has_element?(view, ~s(#task-#{loose.id}.topic-bar[style="#{bar(3)}"]))

      # A new conversation has no topics, so the colours go.
      {:ok, _next} = Coordinator.restart()
      assert has_element?(view, ~s|#task-#{task.id}.topic-bar:not([style*=topic])|)
    end

    test "a task with General alone is neutral", %{conn: conn, coordinator: coordinator} do
      say(coordinator, "Hello.", nil)
      task = running_session(%{parent_id: coordinator.id, name: "Odd job"})
      :ok = Topics.tag_task(task.id, ["General"])

      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, ~s|#task-#{task.id}.topic-bar:not([style*=topic])|)
      refute has_element?(view, "#task-#{task.id}-topics")
    end

    test "the filter's bar and the session page have the task's colour",
         %{conn: conn, coordinator: coordinator} do
      say(coordinator, "Calendar.", ["Calendar"])
      task = running_session(%{parent_id: coordinator.id, name: "Book it"})
      :ok = Topics.tag_task(task.id, ["Calendar"])

      {:ok, view, _html} = live(conn, ~p"/?task=#{task.id}")
      assert has_element?(view, ~s(#conversation-filter.topic-bar[style="#{bar(1)}"]))

      {:ok, page, _html} = live(conn, ~p"/sessions/#{task.id}")
      assert has_element?(page, ~s(#session-header.topic-bar[style="#{bar(1)}"]))
      assert has_element?(page, ~s(#session-topics [data-topic="Calendar"]))

      loose = running_session(%{name: "Loose"})
      {:ok, page, _html} = live(conn, ~p"/sessions/#{loose.id}")
      assert has_element?(page, ~s|#session-header:not(.topic-bar):not([style*=topic])|)
    end
  end

  describe "the topic picker" do
    test "each topic has a dot in its colour, and the button the colour in view",
         %{conn: conn, coordinator: coordinator} do
      end_turn(coordinator)
      say(coordinator, "Calendar.", ["Calendar"])
      say(coordinator, "Mail.", ["Mail"])
      calendar = topic_id(coordinator, "Calendar")
      mail = topic_id(coordinator, "Mail")

      {:ok, view, _html} = live(conn, ~p"/")
      assert has_element?(view, ~s(#topic-option-#{calendar}-colour[style="#{bar(1)}"]))
      assert has_element?(view, ~s(#topic-option-#{mail}-colour[style="#{bar(2)}"]))
      assert has_element?(view, "#topic-picker-icon:not([style*=topic])")

      {:ok, view, _html} = live(conn, ~p"/?topic=#{mail}")
      assert has_element?(view, ~s|#topic-picker-icon[style="color: var(--topic-2)"]|)
    end
  end

  test "the style helpers" do
    assert JosephComponents.topic_bar_style(nil) == nil
    assert JosephComponents.topic_bar_style(3) == bar(3)
    assert JosephComponents.topic_colour(nil) == "var(--topic-none)"
    assert JosephComponents.topic_title([]) == nil
    assert JosephComponents.topic_title(["Mail"]) == "Topic: Mail"
    assert JosephComponents.topic_title([%{name: "A"}, %{name: "B"}]) == "Topics: A, B"
  end
end
