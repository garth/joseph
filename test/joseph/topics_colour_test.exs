defmodule Joseph.TopicsColourTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers, only: [running_session: 1, stop_sessions_on_exit: 0]

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Topics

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

  defp say(joseph, text, topics) do
    {:ok, event} = Tasks.notify_user(joseph, text, nil, nil, topics)
    event
  end

  defp colours(joseph), do: Map.new(Topics.list(joseph.id), &{&1.name, &1.colour})

  defp message_colour(joseph, seq) do
    joseph.id |> Topics.of_messages([seq]) |> Map.get(seq, []) |> Topics.colour()
  end

  describe "a new topic's colour" do
    test "the first topics of a conversation each take the next colour, then they go round" do
      joseph = joseph()
      names = for n <- 1..(Topics.palette() + 2), do: "Topic #{n}"
      for name <- names, do: say(joseph, "About #{name}.", [name])

      colours = colours(joseph)
      assert Enum.map(names, &colours[&1]) == Enum.to_list(1..Topics.palette()) ++ [1, 2]
    end

    test "General has none and takes no colour from the others" do
      joseph = joseph()
      say(joseph, "Nothing in particular.", nil)
      say(joseph, "Fitness.", ["Fitness"])

      assert colours(joseph) == %{"General" => nil, "Fitness" => 1}
    end

    test "a topic made by the user's message in a topic view gets one too" do
      joseph = joseph()
      say(joseph, "Calendar.", ["Calendar"])

      {:ok, _input} =
        Sessions.send_input(joseph.id, %{body: "And mail?", sender: "user", topic: "Mail"})

      assert colours(joseph) == %{"Calendar" => 1, "Mail" => 2}
    end

    test "rebuild/1 gives every topic the colour it had" do
      joseph = joseph()
      for name <- ~w(Alpha Beta Gamma Delta), do: say(joseph, "#{name}.", [name])
      {:ok, _} = Topics.rename(joseph, "Beta", "Alpha")
      say(joseph, "Epsilon.", ["Epsilon"])
      say(joseph, "Nothing.", nil)

      before = colours(joseph)
      assert :ok = Topics.rebuild(joseph.id)
      assert colours(joseph) == before
    end
  end

  describe "renaming" do
    test "a plain rename keeps the colour" do
      joseph = joseph()
      say(joseph, "One.", ["Calendar"])
      say(joseph, "Two.", ["Mail"])

      {:ok, %{merged: false}} = Topics.rename(joseph, "Calendar", "Diary")
      assert colours(joseph) == %{"Diary" => 1, "Mail" => 2}
    end

    test "a merge keeps the colour of the topic merged into, and frees the other's" do
      joseph = joseph()
      moved = say(joseph, "One.", ["Calendar"])
      say(joseph, "Two.", ["Diary"])
      say(joseph, "Three.", ["Mail"])

      {:ok, %{merged: true}} = Topics.rename(joseph, "Calendar", "Diary")
      assert colours(joseph) == %{"Diary" => 2, "Mail" => 3}
      assert message_colour(joseph, moved.seq) == 2

      # The colour the merge freed is the first a new topic takes.
      say(joseph, "Four.", ["Fitness"])
      assert colours(joseph)["Fitness"] == 1
    end

    test "General renamed takes a colour, and a topic renamed to General gives its up" do
      joseph = joseph()
      say(joseph, "Nothing.", nil)
      say(joseph, "One.", ["Calendar"])

      {:ok, _} = Topics.rename(joseph, "General", "Odds and ends")
      assert colours(joseph) == %{"Odds and ends" => 2, "Calendar" => 1}

      {:ok, _} = Topics.rename(joseph, "Calendar", "General")
      assert colours(joseph) == %{"Odds and ends" => 2, "General" => nil}

      before = colours(joseph)
      Topics.rebuild(joseph.id)
      assert colours(joseph) == before
    end

    test "rename_topic leaves a merged message with one colour" do
      joseph = joseph()
      both = say(joseph, "Both.", ["Calendar", "Diary"])

      {:ok, _} = Tools.call(joseph, "rename_topic", %{"from" => "Diary", "to" => "Calendar"})

      assert [%{name: "Calendar", colour: 1}] =
               Topics.of_messages(joseph.id, [both.seq])[both.seq]
    end
  end

  describe "colour/1" do
    test "a message with several topics takes the colour of the first it was given" do
      joseph = joseph()
      say(joseph, "Calendar first.", ["Calendar"])
      both = say(joseph, "Mail, then calendar.", ["Mail", "Calendar"])

      assert Enum.map(Topics.of_messages(joseph.id, [both.seq])[both.seq], & &1.name) ==
               ["Mail", "Calendar"]

      assert message_colour(joseph, both.seq) == 2
    end

    test "General is passed over for a topic that has a colour" do
      assert Topics.colour([%{name: "General", colour: nil}, %{name: "Mail", colour: 4}]) == 4
    end

    test "no topic, or General alone, is no colour" do
      joseph = joseph()
      general = say(joseph, "Nothing.", nil)

      assert message_colour(joseph, general.seq) == nil
      assert Topics.colour([]) == nil
      assert Topics.colour(nil) == nil
    end
  end

  describe "of_tasks/2" do
    test "a task takes the colours its topics have in the conversation" do
      joseph = joseph()
      say(joseph, "Calendar.", ["Calendar"])
      say(joseph, "Mail.", ["Mail"])

      task = running_session(%{parent_id: joseph.id})
      bare = running_session(%{parent_id: joseph.id})
      :ok = Topics.tag_task(task.id, ["Mail", "Calendar", "Unheard of"])

      topics = Topics.of_tasks([task.id, bare.id], joseph.id)

      assert topics[task.id] == [
               %{name: "Mail", colour: 2},
               %{name: "Calendar", colour: 1},
               %{name: "Unheard of", colour: nil}
             ]

      assert Topics.colour(topics[task.id]) == 2
      refute Map.has_key?(topics, bare.id)

      # Outside any conversation the names have no colours.
      assert Topics.of_tasks([task.id], nil)[task.id] |> Enum.all?(&(&1.colour == nil))
      assert Topics.of_tasks([], joseph.id) == %{}
    end

    test "a rename follows into the task's topics" do
      joseph = joseph()
      task = running_session(%{parent_id: joseph.id})
      say(joseph, "Started.", ["Calendar"])
      :ok = Topics.tag_task(task.id, ["Calendar"])

      {:ok, _} = Topics.rename(joseph, "Calendar", "Diary")
      assert Topics.of_tasks([task.id], joseph.id)[task.id] == [%{name: "Diary", colour: 1}]
    end
  end
end
