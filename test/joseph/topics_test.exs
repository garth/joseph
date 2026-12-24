defmodule Joseph.TopicsTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers, only: [running_session: 1, stop_sessions_on_exit: 0]

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Reactions
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Topics
  alias Joseph.Topics.{MessageTopic, Topic}

  setup do
    Fake.observe()
    stop_sessions_on_exit()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    :ok
  end

  defp joseph do
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    Sessions.get_session(session.id)
  end

  # The user writes, and Joseph's agent takes the message up: a turn begins.
  defp user_says(joseph, text) do
    {:ok, _input} = Sessions.send_input(joseph.id, %{body: text, sender: "user"})
    seq_of(joseph, text)
  end

  defp seq_of(joseph, text) do
    Enum.find_value(Sessions.list_events(joseph.id), fn
      %{type: "input_queued", seq: seq, payload: %{"body" => ^text}} -> seq
      _ -> nil
    end)
  end

  defp end_turn(joseph), do: :ok = Sessions.signal(joseph.id, "turn_ended")

  defp names(joseph, seq) do
    joseph.id |> Topics.of_messages([seq]) |> Map.get(seq, []) |> Enum.map(& &1.name)
  end

  defp sources(joseph, seq) do
    joseph.id |> Topics.of_messages([seq]) |> Map.get(seq, []) |> Enum.map(& &1.source)
  end

  defp say(joseph, text, opts \\ []) do
    {:ok, event} = Tasks.notify_user(joseph, text, opts[:about], nil, opts[:topics])
    event
  end

  describe "normalise/1 and check/1" do
    test "trims a name and makes each run of white space one space" do
      assert Topics.normalise("  Topic \n  filter ") == {:ok, "Topic filter"}
    end

    test "refuses an empty name, a long one, a control character and a secret" do
      assert {:error, _} = Topics.normalise("   ")
      assert {:error, message} = Topics.normalise(String.duplicate("a", 41))
      assert message =~ "40 characters"
      assert {:ok, _} = Topics.normalise(String.duplicate("a", 40))
      assert {:error, _} = Topics.normalise("Topic​filter")
      assert {:error, message} = Topics.normalise("ghp_8KqN2vXyZ4mT7pLw9RcJ3fHs6DbGe1UoAi5Y")
      assert message =~ "password, token or key"
      assert {:error, _} = Topics.normalise(42)
    end

    test "takes three names at most, counting a repeat once" do
      assert {:ok, ["A", "B", "C"]} = Topics.check(["A", "B", "b", "C"])
      assert {:error, message} = Topics.check(["A", "B", "C", "D"])
      assert message =~ "3 topics at most"
    end

    test "folds case fully" do
      assert Topics.key("STRASSE") == Topics.key("Straße")
    end
  end

  describe "Joseph's messages" do
    test "are filed under the topics named, made on first use" do
      joseph = joseph()
      event = say(joseph, "Planned.", topics: ["Topic filter", "Calendar"])

      assert event.payload["topics"] == ["Topic filter", "Calendar"]
      assert names(joseph, event.seq) == ["Topic filter", "Calendar"]
      assert sources(joseph, event.seq) == ["joseph", "joseph"]

      assert [%{name: "Calendar", count: 1}, %{name: "Topic filter", count: 1}] =
               joseph.id |> Topics.list() |> Enum.sort_by(& &1.name)
    end

    test "take a topic's first spelling whatever the case" do
      joseph = joseph()
      say(joseph, "One.", topics: ["Topic filter"])
      event = say(joseph, "Two.", topics: ["topic FILTER"])

      assert event.payload["topics"] == ["Topic filter"]
      assert [%{name: "Topic filter", count: 2}] = Topics.list(joseph.id)
    end

    test "go under General when nothing names a topic, as a default and not Joseph's" do
      joseph = joseph()
      event = say(joseph, "Hello.")
      assert names(joseph, event.seq) == ["General"]
      assert event.payload["topics_source"] == "default"
      assert sources(joseph, event.seq) == ["default"]
    end

    test "with no topics, leave an answered message in the view it was sent in" do
      joseph = joseph()
      seq = user_says(joseph, "Any news?")

      Sessions.append_event(joseph.id, %{
        type: "topics_set",
        payload: %{files: [%{seq: seq, topics: ["Calendar"], source: "view"}]}
      })

      # The answer takes the view's topic, as the view's, and a General
      # default never moves the message out of it.
      event = say(joseph, "Nothing yet.")
      assert event.payload["topics_source"] == "view"
      assert names(joseph, seq) == ["Calendar"]
      assert sources(joseph, seq) == ["view"]
    end

    test "with no topics and an unfiled answer, file both as a default" do
      joseph = joseph()
      seq = user_says(joseph, "Any news?")
      event = say(joseph, "Nothing yet.")
      assert sources(joseph, event.seq) == ["default"]
      assert sources(joseph, seq) == ["default"]
    end

    test "take the topics of the tasks they name" do
      joseph = joseph()
      task = running_session(%{parent_id: joseph.id})
      Topics.tag_task(task.id, ["Fitness app"])

      event = say(joseph, "It is done.", about: [task.id])
      assert names(joseph, event.seq) == ["Fitness app"]
      assert sources(joseph, event.seq) == ["joseph"]
    end

    test "take the topics of the user's message they answer" do
      joseph = joseph()
      say(joseph, "Earlier.", topics: ["Calendar"])
      end_turn(joseph)

      seq = user_says(joseph, "What about Tuesday?")

      Sessions.append_event(joseph.id, %{
        type: "topics_set",
        payload: %{files: [%{seq: seq, topics: ["Calendar"], source: "view"}]}
      })

      event = say(joseph, "Tuesday is free.")
      assert names(joseph, event.seq) == ["Calendar"]
    end

    test "refuse a name that is not allowed, and send nothing" do
      joseph = joseph()

      assert {:error, message} =
               Tasks.notify_user(joseph, "Hi.", nil, nil, ["A", "B", "C", "D"])

      assert message =~ "3 topics at most"
      assert {:error, _} = Tasks.notify_user(joseph, "Hi.", nil, nil, [String.duplicate("x", 50)])
      refute Enum.any?(Sessions.list_events(joseph.id), &(&1.type == "user_notified"))
      assert Topics.list(joseph.id) == []
    end

    test "refuse a new topic past the conversation's cap, naming the topics there are" do
      joseph = joseph()
      now = DateTime.utc_now()

      Repo.insert_all(
        Topic,
        for n <- 1..Topics.max_per_conversation() do
          %{session_id: joseph.id, name: "Topic #{n}", key: "topic #{n}", inserted_at: now}
        end
      )

      assert {:error, message} = Tasks.notify_user(joseph, "Hi.", nil, nil, ["Something new"])
      assert message =~ "Topic 1"
      assert {:ok, _} = Tasks.notify_user(joseph, "Hi.", nil, nil, ["topic 7"])
    end

    test "a reply passed on from the terminal has a topic too" do
      joseph = joseph()
      user_says(joseph, "Hello?")

      :ok =
        Sessions.signal(joseph.id, "turn_ended", %{"last_assistant_message" => "Hello there."})

      [event] = for %{type: "user_notified"} = event <- Sessions.list_events(joseph.id), do: event
      assert event.payload["source"] == "reply"
      assert names(joseph, event.seq) == ["General"]
    end
  end

  describe "the user's messages" do
    test "are filed under the topics of Joseph's answer" do
      joseph = joseph()
      seq = user_says(joseph, "Can the chat be filtered?")
      event = say(joseph, "Yes, here is a plan.", topics: ["Topic filter"])

      assert event.payload["answers"] == [seq]
      assert names(joseph, seq) == ["Topic filter"]
      assert sources(joseph, seq) == ["joseph"]
    end

    test "a later message of the turn with topics of its own leaves an answered one alone" do
      joseph = joseph()
      seq = user_says(joseph, "How is the calendar?")
      say(joseph, "The calendar is fine.", topics: ["Calendar"])

      # Later in the same turn, about other work: a report from a task, say.
      other = say(joseph, "The gym plan is done.", topics: ["Fitness"])
      assert other.payload["answers"] == []

      task = running_session(%{name: "groceries", parent_id: joseph.id})
      Topics.tag_task(task.id, ["Errands"])
      about = say(joseph, "Groceries are ordered.", about: [task.id])
      assert about.payload["answers"] == []
      assert names(joseph, about.seq) == ["Errands"]

      assert names(joseph, seq) == ["Calendar"]
    end

    test "a later message with no topics of its own still answers the turn's question" do
      joseph = joseph()
      seq = user_says(joseph, "How is the calendar?")
      say(joseph, "The calendar is fine.", topics: ["Calendar"])
      more = say(joseph, "And Friday is free too.")

      assert more.payload["answers"] == [seq]
      assert names(joseph, more.seq) == ["Calendar"]
    end

    test "Joseph's answer replaces a weaker guess, and the user's choice stays" do
      joseph = joseph()
      seq = user_says(joseph, "Book the dentist")

      Sessions.append_event(joseph.id, %{
        type: "topics_set",
        payload: %{files: [%{seq: seq, topics: ["General"], source: "default"}]}
      })

      say(joseph, "Booked.", topics: ["Errands"])
      assert names(joseph, seq) == ["Errands"]

      Sessions.append_event(joseph.id, %{
        type: "topics_set",
        payload: %{files: [%{seq: seq, topics: ["Health"], source: "user"}]}
      })

      say(joseph, "Reminder set.", topics: ["Calendar"])
      assert names(joseph, seq) == ["Health"]
      assert sources(joseph, seq) == ["user"]
    end

    test "a message typed into a turn is filed with the answer" do
      Fake.mid_turn(true)
      joseph = joseph()
      first = user_says(joseph, "Start the filter")
      second = user_says(joseph, "and make it quick")
      assert second

      event = say(joseph, "On it.", topics: ["Topic filter"])
      assert event.payload["answers"] == [first, second]
      assert names(joseph, second) == ["Topic filter"]
    end

    test "a message answered in an earlier turn is not filed again" do
      joseph = joseph()
      first = user_says(joseph, "First")
      say(joseph, "One.", topics: ["A"])
      end_turn(joseph)

      second = user_says(joseph, "Second")
      say(joseph, "Two.", topics: ["B"])

      assert names(joseph, first) == ["A"]
      assert names(joseph, second) == ["B"]
    end

    test "a reaction files the message it is on" do
      joseph = joseph()
      seq = user_says(joseph, "Thanks!")
      {:ok, event} = Reactions.react_to_user(joseph, "👍", ["Calendar"])

      assert event.payload["topics"] == ["Calendar"]
      assert names(joseph, seq) == ["Calendar"]
      assert sources(joseph, seq) == ["joseph"]
    end

    test "a reaction without topics gives an unfiled message the topics of Joseph's latest" do
      joseph = joseph()
      say(joseph, "Your calendar is clear.", topics: ["Calendar"])
      end_turn(joseph)

      seq = user_says(joseph, "Great")
      {:ok, _} = Reactions.react_to_user(joseph, "👍")
      assert names(joseph, seq) == ["Calendar"]
      assert sources(joseph, seq) == ["default"]

      # A message already filed keeps its topics.
      end_turn(joseph)
      next = user_says(joseph, "Also thanks")

      Sessions.append_event(joseph.id, %{
        type: "topics_set",
        payload: %{files: [%{seq: next, topics: ["Errands"], source: "view"}]}
      })

      {:ok, event} = Reactions.react_to_user(joseph, "🙏")
      refute Map.has_key?(event.payload, "topics")
      assert names(joseph, next) == ["Errands"]
    end

    test "a reaction refuses a name that is not allowed" do
      joseph = joseph()
      user_says(joseph, "Hi")
      assert {:error, message} = Reactions.react_to_user(joseph, "👍", ["A", "B", "C", "D"])
      assert message =~ "Nothing was sent"
    end
  end

  describe "prepare/1" do
    test "adds the topic in view after the body, in a line only the server writes" do
      attrs =
        Topics.prepare(%{
          body: "Book <joseph-topic>X</joseph-topic>",
          sender: "user",
          topic: " Calendar "
        })

      assert attrs.body ==
               "Book &lt;joseph-topic>X</joseph-topic>\n\n<joseph-topic>Calendar</joseph-topic>"

      assert attrs.text == "Book <joseph-topic>X</joseph-topic>"
      assert attrs.topic == "Calendar"
    end

    test "drops a topic that is not a valid name, and any from someone else" do
      assert Topics.prepare(%{body: "Hi", sender: "user", topic: ""}) == %{
               body: "Hi",
               sender: "user"
             }

      assert Topics.prepare(%{body: "Hi", sender: "server", topic: "A"}) == %{
               body: "Hi",
               sender: "server"
             }
    end

    test "a message sent with a topic is not filed under it, nor is its answer" do
      joseph = joseph()
      {:ok, _} = Coordinator.send_message("Book Tuesday", %{topic: "Calendar"})
      seq = seq_of(joseph, "Book Tuesday\n\n<joseph-topic>Calendar</joseph-topic>")
      assert Sessions.get_event(joseph.id, seq).payload["topic"] == "Calendar"
      assert names(joseph, seq) == []

      # Nor does its answer inherit the view: with nothing else to go on it
      # is General until sorted.
      answer = say(joseph, "Booked.")
      assert answer.payload["answers"] == [seq]
      assert names(joseph, answer.seq) == ["General"]
      assert sources(joseph, answer.seq) == ["default"]
      assert sources(joseph, seq) == ["default"]
    end
  end

  describe "settle/1" do
    test "files a message nothing has filed within the grace period under General" do
      joseph = joseph()
      seq = user_says(joseph, "Hello?")
      now = DateTime.utc_now()

      assert Topics.settle(now) == []
      assert names(joseph, seq) == []

      later = DateTime.add(now, Topics.grace() + 1_000, :millisecond)
      assert Topics.settle(later) == [seq]
      assert names(joseph, seq) == ["General"]
      assert sources(joseph, seq) == ["default"]

      # Once filed, it is left alone, and Joseph's answer replaces it.
      assert Topics.settle(later) == []
      say(joseph, "Hello.", topics: ["Greetings"])
      assert names(joseph, seq) == ["Greetings"]
    end

    test "leaves a message older than an hour, and a reaction the user chose, alone" do
      joseph = joseph()
      seq = user_says(joseph, "Long ago")
      much_later = DateTime.add(DateTime.utc_now(), 2, :hour)

      assert Topics.settle(much_later) == []
      assert names(joseph, seq) == []
    end
  end

  describe "tasks" do
    test "start_task gives the task the topics named" do
      joseph = joseph()

      assert {:ok, %{task: task}} =
               Tools.call(joseph, "start_task", %{
                 "brief" => "Build it",
                 "topics" => ["Topic filter"]
               })

      assert Topics.of_task(task.id) == ["Topic filter"]
    end

    test "without topics, a task takes those of the message Joseph is answering" do
      joseph = joseph()
      seq = user_says(joseph, "Look at my calendar")

      Sessions.append_event(joseph.id, %{
        type: "topics_set",
        payload: %{files: [%{seq: seq, topics: ["Calendar"], source: "view"}]}
      })

      assert {:ok, %{task: task}} = Tools.call(joseph, "start_task", %{"brief" => "Check it"})
      assert Topics.of_task(task.id) == ["Calendar"]
    end

    test "a bad topic starts nothing" do
      joseph = joseph()

      assert {:error, message} =
               Tools.call(joseph, "start_task", %{"brief" => "x", "topics" => [""]})

      assert message =~ "Nothing was started"
      refute Repo.exists?(from s in Joseph.Sessions.Session, where: s.kind == "worker")
    end

    test "a message naming a task with no topics gives it the message's" do
      joseph = joseph()
      task = running_session(%{parent_id: joseph.id})

      say(joseph, "Started.", about: [task.id], topics: ["Fitness app"])
      assert Topics.of_task(task.id) == ["Fitness app"]

      # Its later messages that give none take them.
      event = say(joseph, "Done.", about: [task.id])
      assert names(joseph, event.seq) == ["Fitness app"]
    end
  end

  describe "conversations" do
    test "a new conversation starts with no topics" do
      joseph = joseph()
      say(joseph, "One.", topics: ["Topic filter"])

      {:ok, next} = Coordinator.restart()
      assert next.id != joseph.id
      assert Topics.list(next.id) == []
      assert [_] = Topics.list(joseph.id)
    end

    test "a conversation that has ended takes no topics" do
      joseph = joseph()
      {:ok, _next} = Coordinator.restart()
      ended = Sessions.get_session(joseph.id)

      assert {:error, :conversation_ended} =
               Tasks.notify_user(ended, "Late.", nil, nil, ["Late"])

      assert {:error, :conversation_ended} =
               Sessions.append_event(ended.id, %{
                 type: "topics_set",
                 payload: %{files: [%{seq: 1, topics: ["Late"], source: "user"}]}
               })

      assert Topics.list(ended.id) == []
    end

    test "rebuild/1 writes the same rows from the log" do
      joseph = joseph()
      seq = user_says(joseph, "Plan it")
      say(joseph, "Planned.", topics: ["Topic filter"])
      say(joseph, "And the calendar.", topics: ["Calendar"])

      rows = fn ->
        Repo.all(
          from m in MessageTopic,
            join: t in Topic,
            on: t.id == m.topic_id,
            where: m.session_id == ^joseph.id,
            order_by: [m.seq, t.name],
            select: {m.seq, t.name, m.source}
        )
      end

      before = rows.()
      assert {seq, "Topic filter", "joseph"} in before
      assert :ok = Topics.rebuild(joseph.id)
      assert rows.() == before
    end
  end

  describe "the tools" do
    test "notify_user takes topics, and one name alone" do
      joseph = joseph()

      assert {:ok, %{topics: ["Topic filter"]}} =
               Tools.call(joseph, "notify_user", %{"message" => "Hi.", "topics" => "Topic filter"})

      schema = Enum.find(Tools.list(joseph), &(&1.name == "notify_user")).inputSchema
      assert schema.properties.topics.type == "array"
      assert schema.required == ["message"]
    end

    test "list_topics gives this conversation's topics with their counts" do
      joseph = joseph()
      say(joseph, "One.", topics: ["Calendar"])
      say(joseph, "Two.", topics: ["Topic filter"])
      say(joseph, "Three.", topics: ["Topic filter"])

      assert {:ok,
              %{topics: [%{name: "Topic filter", messages: 2}, %{name: "Calendar", messages: 1}]}} =
               Tools.call(joseph, "list_topics", %{})
    end

    # Review of PR #172, finding 16: a name is checked when it is written,
    # and one admitted under older rules was given as it was stored.
    test "list_topics masks a name admitted under older rules" do
      joseph = joseph()
      say(joseph, "One.", topics: ["Calendar"])

      Repo.insert!(%Topic{
        session_id: joseph.id,
        name: "Mail pwd: swordfish",
        key: "mail pwd: swordfish",
        colour: 2
      })

      assert {:ok, %{topics: topics}} = Tools.call(joseph, "list_topics", %{})
      names = Enum.map(topics, & &1.name)
      assert "Calendar" in names
      assert "Mail pwd: [redacted]" in names
      refute inspect(topics) =~ "swordfish"

      # A refusal that lists the topics masks them too.
      assert {:error, refusal} =
               Tools.call(joseph, "rename_topic", %{"from" => "Nothing", "to" => "Other"})

      assert refusal =~ "Mail pwd: [redacted]"
      refute refusal =~ "swordfish"
    end

    test "react_to_user takes topics" do
      joseph = joseph()
      seq = user_says(joseph, "Thanks")

      assert {:ok, _} =
               Tools.call(joseph, "react_to_user", %{"emoji" => "👍", "topics" => ["Thanks"]})

      assert names(joseph, seq) == ["Thanks"]
    end

    test "rename_topic moves every message to the new name and counts them" do
      joseph = joseph()
      say(joseph, "One.", topics: ["Calendar"])
      say(joseph, "Two.", topics: ["Calendar", "Mail"])

      assert {:ok, %{name: "Diary", messages: 2, merged: false}} =
               Tools.call(joseph, "rename_topic", %{"from" => "calendar", "to" => "Diary"})

      assert Enum.sort(Enum.map(Topics.list(joseph.id), &{&1.name, &1.count})) ==
               [{"Diary", 2}, {"Mail", 1}]

      Topics.rebuild(joseph.id)

      assert Enum.sort(Enum.map(Topics.list(joseph.id), &{&1.name, &1.count})) ==
               [{"Diary", 2}, {"Mail", 1}]
    end

    test "renaming onto an existing topic merges, with no duplicate link" do
      joseph = joseph()
      both = say(joseph, "Both.", topics: ["Calendar", "Diary"])
      say(joseph, "Old.", topics: ["Calendar"])
      say(joseph, "New.", topics: ["Diary"])

      assert {:ok, %{name: "Diary", messages: 3, merged: true}} =
               Tools.call(joseph, "rename_topic", %{"from" => "Calendar", "to" => "DIARY"})

      assert [%{name: "Diary", count: 3}] = Topics.list(joseph.id)
      assert names(joseph, both.seq) == ["Diary"]
      assert Repo.aggregate(MessageTopic, :count) == 3
    end

    test "a change of case renames in place" do
      joseph = joseph()
      say(joseph, "One.", topics: ["calendar"])

      assert {:ok, %{name: "Calendar", messages: 1, merged: false}} =
               Tools.call(joseph, "rename_topic", %{"from" => "calendar", "to" => "Calendar"})
    end

    test "rename_topic refuses an unknown, empty, long or identical name" do
      joseph = joseph()
      say(joseph, "One.", topics: ["Calendar"])

      assert {:error, unknown} =
               Tools.call(joseph, "rename_topic", %{"from" => "Mail", "to" => "X"})

      assert unknown =~ "Calendar"

      assert {:error, _} =
               Tools.call(joseph, "rename_topic", %{"from" => "Calendar", "to" => "  "})

      assert {:error, _} =
               Tools.call(joseph, "rename_topic", %{
                 "from" => "Calendar",
                 "to" => String.duplicate("a", 41)
               })

      assert {:error, _} =
               Tools.call(joseph, "rename_topic", %{"from" => "Calendar", "to" => "Calendar"})

      assert [%{name: "Calendar", count: 1}] = Topics.list(joseph.id)
    end
  end

  describe "move_messages" do
    defp file_as(joseph, seq, topics, source) do
      {:ok, _} =
        Sessions.append_event(joseph.id, %{
          type: "topics_set",
          payload: %{files: [%{seq: seq, topics: topics, source: source}]}
        })
    end

    defp rows(joseph) do
      Repo.all(
        from m in MessageTopic,
          join: t in Topic,
          on: t.id == m.topic_id,
          where: m.session_id == ^joseph.id,
          order_by: [m.seq, t.name],
          select: {m.seq, t.name, m.source}
      )
    end

    test "replaces topics filed by joseph, the user, the view or the default" do
      joseph = joseph()
      a = say(joseph, "Soup recipe.", topics: ["Calendar"]).seq
      b = user_says(joseph, "Soup please")
      c = user_says(joseph, "More soup")
      d = user_says(joseph, "Even more soup")
      file_as(joseph, b, ["Calendar"], "user")
      file_as(joseph, c, ["Calendar"], "view")
      file_as(joseph, d, ["Calendar"], "default")

      assert {:ok, %{moved: moved, topics: ["Cooking"], created: ["Cooking"]}} =
               Tools.call(joseph, "move_messages", %{
                 "seqs" => [a, b, c, d],
                 "topics" => ["Cooking"]
               })

      assert moved == [a, b, c, d]

      for seq <- [a, b, c, d] do
        assert names(joseph, seq) == ["Cooking"]
        assert sources(joseph, seq) == ["joseph"]
      end
    end

    test "a new topic gets a colour, an existing one keeps its own" do
      joseph = joseph()
      a = say(joseph, "One.", topics: ["Calendar"]).seq
      calendar = Enum.find(Topics.list(joseph.id), &(&1.name == "Calendar"))

      assert {:ok, %{created: ["Cooking"]}} =
               Tools.call(joseph, "move_messages", %{"seqs" => [a], "topics" => ["Cooking"]})

      cooking = Enum.find(Topics.list(joseph.id), &(&1.name == "Cooking"))
      assert cooking.colour in 1..Topics.palette()
      assert cooking.colour != calendar.colour

      assert {:ok, %{created: []}} =
               Tools.call(joseph, "move_messages", %{"seqs" => [a], "topics" => ["COOKING"]})

      assert names(joseph, a) == ["Cooking"]
    end

    test "later automatic filings do not take it back" do
      joseph = joseph()
      seq = user_says(joseph, "Soup")
      {:ok, _} = Tools.call(joseph, "move_messages", %{"seqs" => [seq], "topics" => ["Cooking"]})
      file_as(joseph, seq, ["Calendar"], "default")
      file_as(joseph, seq, ["Calendar"], "classifier")
      assert names(joseph, seq) == ["Cooking"]
    end

    test "rebuild/1 reproduces moves, colours included" do
      joseph = joseph()
      a = say(joseph, "One.", topics: ["Calendar"]).seq
      b = user_says(joseph, "Two")
      file_as(joseph, b, ["Calendar"], "user")

      {:ok, _} =
        Tools.call(joseph, "move_messages", %{"seqs" => [a, b], "topics" => ["Cooking", "Mail"]})

      before = rows(joseph)
      topics = Enum.map(Topics.list(joseph.id), &{&1.name, &1.colour, &1.count})
      assert {a, "Cooking", "joseph"} in before
      assert :ok = Topics.rebuild(joseph.id)
      assert rows(joseph) == before
      assert Enum.map(Topics.list(joseph.id), &{&1.name, &1.colour, &1.count}) == topics
    end

    test "refuses unknown seqs, bad names and too many, changing nothing" do
      joseph = joseph()
      a = say(joseph, "One.", topics: ["Calendar"]).seq
      before = rows(joseph)

      assert {:error, message} =
               Tools.call(joseph, "move_messages", %{"seqs" => [a, 9999], "topics" => ["X"]})

      assert message =~ "9999"

      assert {:error, _} =
               Tools.call(joseph, "move_messages", %{"seqs" => [a], "topics" => ["  "]})

      assert {:error, message} =
               Tools.call(joseph, "move_messages", %{
                 "seqs" => [a],
                 "topics" => ["ghp_8KqN2vXyZ4mT7pLw9RcJ3fHs6DbGe1UoAi5Y"]
               })

      assert message =~ "password, token or key"

      assert {:error, _} =
               Tools.call(joseph, "move_messages", %{
                 "seqs" => [a],
                 "topics" => ["A", "B", "C", "D"]
               })

      assert {:error, _} = Tools.call(joseph, "move_messages", %{"seqs" => [a], "topics" => []})
      assert {:error, _} = Tools.call(joseph, "move_messages", %{"seqs" => [], "topics" => ["X"]})

      assert {:error, message} =
               Tools.call(joseph, "move_messages", %{
                 "seqs" => Enum.to_list(1..51),
                 "topics" => ["X"]
               })

      assert message =~ "50"
      assert rows(joseph) == before
    end

    test "refuses a seq that is not a message, and another conversation's" do
      joseph = joseph()
      say(joseph, "One.", topics: ["Calendar"])
      status = Enum.find(Sessions.list_events(joseph.id), &(&1.type == "status_changed"))

      assert {:error, _} =
               Tools.call(joseph, "move_messages", %{"seqs" => [status.seq], "topics" => ["X"]})
    end
  end
end
