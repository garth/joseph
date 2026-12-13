defmodule Joseph.Topics.ClassifierTest do
  # Not async: the settings and the model's stub are shared by every
  # process.
  use Joseph.DataCase

  import Joseph.DictationHelpers, only: [enable_dictation: 1]
  import Joseph.SessionHelpers, only: [stop_sessions_on_exit: 0]

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Topics
  alias Joseph.Topics.Classifier

  setup do
    Fake.observe()
    stop_sessions_on_exit()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    joseph = Sessions.get_session(session.id)
    {:ok, _} = Tasks.notify_user(joseph, "Your calendar is clear.", nil, nil, ["Calendar"])
    {:ok, _} = Tasks.notify_user(joseph, "The filter is planned.", nil, nil, ["Topic filter"])
    :ok = Sessions.signal(session.id, "turn_ended")
    %{joseph: joseph}
  end

  defp use_backend(backend) do
    Application.put_env(:joseph, :topic_classifier, backend)
    on_exit(fn -> Application.put_env(:joseph, :topic_classifier, "off") end)
  end

  defp send_user(joseph, text, topic \\ nil) do
    {:ok, input} = Sessions.send_input(joseph.id, %{body: text, sender: "user", topic: topic})
    input.seq
  end

  defp seq_of(joseph, input_seq) do
    Enum.find_value(Sessions.list_events(joseph.id), fn
      %{type: "input_queued", seq: seq, payload: %{"input_seq" => ^input_seq}} -> seq
      _ -> nil
    end)
  end

  defp model_says(answer) do
    test = self()

    Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:asked, JSON.decode!(body)})

      case answer do
        :down -> Req.Test.transport_error(conn, :econnrefused)
        content -> Req.Test.json(conn, %{"choices" => [%{"message" => %{"content" => content}}]})
      end
    end)
  end

  describe "backend/0" do
    test "is local with the local model, words without, or as configured" do
      Application.delete_env(:joseph, :topic_classifier)
      on_exit(fn -> Application.put_env(:joseph, :topic_classifier, "off") end)
      assert Classifier.backend() == "words"

      enable_dictation(llm_url: "http://llm.test")
      assert Classifier.backend() == "local"

      Application.put_env(:joseph, :topic_classifier, "words")
      assert Classifier.backend() == "words"
    end
  end

  describe "words/3" do
    test "finds the one topic a message names, as whole words in any case" do
      names = ["Calendar", "Topic filter", "Fitness log"]
      assert Classifier.words("Is my CALENDAR free on Friday?", names) == {["Calendar"], true}
      assert Classifier.words("the topic-filter needs work", names) == {["Topic filter"], true}
      assert Classifier.words("calendars are hard", names) == nil
      assert Classifier.words("calendar and fitness log", names) == nil

      assert Classifier.words("calendar and fitness log", names, "Calendar") ==
               {["Calendar"], true}
    end
  end

  describe "run/2" do
    test "files a message sent under All topics with a sure guess", %{joseph: joseph} do
      use_backend("words")
      input = send_user(joseph, "Is my calendar free on Friday?")
      seq = seq_of(joseph, input)

      assert {:ok, event} = Classifier.run(joseph.id, input)
      assert event.type == "topic_guessed"

      assert %{"seq" => ^seq, "topics" => ["Calendar"], "sure" => true, "by" => "words"} =
               event.payload

      assert [%{name: "Calendar", source: "classifier"}] =
               Topics.of_messages(joseph.id, [seq])[seq]

      # Once only.
      assert Classifier.run(joseph.id, input) == :skipped
    end

    test "does not change a message sent in a topic view, and says what it guessed", %{
      joseph: joseph
    } do
      use_backend("words")
      input = send_user(joseph, "Also look at my calendar for Friday", "Topic filter")
      seq = seq_of(joseph, input)

      assert {:ok, event} = Classifier.run(joseph.id, input)
      assert %{"topics" => ["Calendar"], "in_view" => "Topic filter"} = event.payload
      assert [%{name: "Topic filter", source: "view"}] = Topics.of_messages(joseph.id, [seq])[seq]
    end

    test "leaves a short message alone", %{joseph: joseph} do
      use_backend("words")
      assert Classifier.run(joseph.id, send_user(joseph, "calendar thanks")) == :skipped
    end

    test "asks the local model, held to the topic names", %{joseph: joseph} do
      use_backend("local")
      enable_dictation(llm_url: "http://llm.test")
      model_says(~s({"topic": "none", "sure": true}))
      input = send_user(joseph, "Order more coffee beans please", "Calendar")

      assert {:ok, event} = Classifier.run(joseph.id, input)
      assert %{"topics" => [], "sure" => true, "by" => "local"} = event.payload
      assert_received {:asked, request}

      # The most recently used first: the message itself is under Calendar.
      assert request["response_format"]["json_schema"]["schema"]["properties"]["topic"]["enum"] ==
               ["Calendar", "Topic filter", "none"]

      content = request["messages"] |> List.last() |> Map.get("content")
      assert content =~ "Topic being read: Calendar"
      # Each topic with the start of its latest message.
      assert content =~ "- Topic filter: The filter is planned."
    end

    test "falls back to the word match when the model is down or answers badly", %{
      joseph: joseph
    } do
      use_backend("local")
      enable_dictation(llm_url: "http://llm.test")

      model_says(:down)
      input = send_user(joseph, "Is my calendar free on Friday?")

      assert {:ok, %{payload: %{"by" => "words", "topics" => ["Calendar"]}}} =
               Classifier.run(joseph.id, input)

      model_says(~s({"topic": "Made up", "sure": true}))
      input = send_user(joseph, "Is the topic filter done yet?")
      assert {:ok, %{payload: %{"by" => "words"}}} = Classifier.run(joseph.id, input)
    end

    test "Joseph's answer replaces the guess", %{joseph: joseph} do
      use_backend("words")
      :ok = Sessions.signal(joseph.id, "ready")
      input = send_user(joseph, "Is my calendar free on Friday?")
      seq = seq_of(joseph, input)
      {:ok, _} = Classifier.run(joseph.id, input)

      {:ok, _} = Tasks.notify_user(Sessions.get_session(joseph.id), "Free.", nil, nil, ["Friday"])
      assert [%{name: "Friday", source: "joseph"}] = Topics.of_messages(joseph.id, [seq])[seq]
    end
  end

  describe "Topics.choose/4" do
    test "files a message as the user's choice, which Joseph's answer does not replace", %{
      joseph: joseph
    } do
      :ok = Sessions.signal(joseph.id, "ready")
      seq = seq_of(joseph, send_user(joseph, "Book the dentist", "Calendar"))

      assert {:ok, _} = Topics.choose(joseph.id, seq, "Errands")
      assert [%{name: "Errands", source: "user"}] = Topics.of_messages(joseph.id, [seq])[seq]

      {:ok, _} =
        Tasks.notify_user(Sessions.get_session(joseph.id), "Booked.", nil, nil, ["Health"])

      assert [%{name: "Errands"}] = Topics.of_messages(joseph.id, [seq])[seq]
    end

    test "takes only a message from the user", %{joseph: joseph} do
      assert {:error, _} = Topics.choose(joseph.id, 1, "Errands")
    end
  end
end
