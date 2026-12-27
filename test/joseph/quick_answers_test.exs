defmodule Joseph.QuickAnswersTest do
  @moduledoc """
  The quick lane as a whole: the order of its steps, that it fails
  closed, and above all that it is cut off from everything of the user's.
  The lane's requests are caught by stubs, so the tests can read every
  byte that would have left it.
  """

  use Joseph.DataCase, async: false

  import Ecto.Query
  import Joseph.QuickHelpers
  import Joseph.SessionHelpers
  import Joseph.VaultHelpers

  alias Joseph.Coordinator
  alias Joseph.Drafts.Draft
  alias Joseph.Harness.Fake
  alias Joseph.QuickAnswers
  alias Joseph.QuickAnswers.Classifier
  alias Joseph.QuickAnswers.Model
  alias Joseph.QuickAnswers.Names
  alias Joseph.QuickAnswers.Phrase
  alias Joseph.QuickAnswers.Words
  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias Joseph.Sessions.Input
  alias Joseph.Sessions.Session
  alias Joseph.Topics.Topic
  alias Joseph.Vault

  @now ~U[2026-12-24 14:32:10Z]
  @fixture Path.expand("../support/fixtures/quick_requests.txt", __DIR__)
  @external_resource @fixture

  @requests (for line <- File.stream!(@fixture),
                 line = String.trim_trailing(line, "\n"),
                 line != "" and not String.starts_with?(line, "#") do
               [label, text] = String.split(line, "\t", parts: 2)
               {label, text}
             end)

  defp requests(label), do: for({^label, text} <- @requests, do: text)

  # Every request the lane made, as the stubs saw them, each as text.
  defp sent(acc \\ []) do
    receive do
      {:classifier, body} -> sent([JSON.encode!(body) | acc])
      {:local_answer, body} -> sent([JSON.encode!(body) | acc])
      {:outside, conn, body} -> sent([conn.query_string <> " " <> JSON.encode!(body) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp info_log(fun) do
    level = Logger.level()
    Logger.configure(level: :info)

    try do
      ExUnit.CaptureLog.capture_log([level: :info], fun)
    after
      Logger.configure(level: level)
    end
  end

  describe "the steps" do
    setup do
      enable_quick()
    end

    test "the lane is off until it is switched on, and then asks nobody" do
      Application.put_env(:joseph, :quick_answers, enabled: false)
      local_model(1.0)

      assert QuickAnswers.answer("What time is it?", now: @now) == {:unlock, :off}
      assert QuickAnswers.answer("What is the capital of France?") == {:unlock, :off}
      assert sent() == []
    end

    test "a sum, the time and the date are answered in code, with no model" do
      local_model(1.0)

      assert {:quick, :sum, "12 times 12 is 144."} =
               QuickAnswers.answer("What's 12 times 12?", now: @now)

      assert {:quick, :time, _} = QuickAnswers.answer("What time is it?", now: @now)
      assert {:quick, :date, _} = QuickAnswers.answer("What's the date?", now: @now)

      assert {:quick, :conversion, _} =
               QuickAnswers.answer("How many kilometres in 10 miles?", now: @now)

      assert sent() == []
    end

    test "a question of general knowledge is sorted, then answered" do
      local_model(0.999, "Canberra is the capital of Australia.")

      assert QuickAnswers.answer("Hey Joseph, what's the capital of Australia?") ==
               {:quick, :answer, "Canberra is the capital of Australia."}

      assert_receive {:classifier, _body}
      assert_receive {:local_answer, _body}
    end

    test "the weather comes from the weather service and no model" do
      enable_quick(place: "Leeds", latitude: 53.8, longitude: -1.55)
      local_model(1.0)
      weather_says()

      assert {:quick, :weather,
              "I can't tell where you are just now. In Leeds it's overcast" <> _} =
               QuickAnswers.answer("What's the weather like?")

      assert [query] = sent()
      assert query =~ "latitude=53.8"
    end

    test "a question about the wind is told the wind, however light it is" do
      weather_says()
      enable_quick(place: "Leeds", latitude: 53.8, longitude: -1.55)

      assert {:quick, :weather, windy} = QuickAnswers.answer("Is it windy in Leeds?")
      assert windy =~ "The wind is 17 kilometres an hour."
      assert {:quick, :weather, cold} = QuickAnswers.answer("Is it cold in Leeds?")
      refute cold =~ "wind"
    end

    test "the weather with no location and no place set says so" do
      assert {:quick, :weather, "I can't tell where you are just now." <> _} =
               QuickAnswers.answer("What's the weather like?")
    end

    test "the weather at a private place, or with the service down, is an unlock" do
      assert QuickAnswers.answer("What's the weather like at home?") == {:unlock, :private_place}

      enable_quick(place: "Leeds", latitude: 53.8, longitude: -1.55)
      outside(fn conn, _ -> Plug.Conn.send_resp(conn, 500, "") end)
      assert QuickAnswers.answer("What's the weather like?") == {:unlock, :service_failed}
    end

    test "the word list refuses before any model is asked" do
      local_model(1.0)

      assert QuickAnswers.answer("What's on my calendar tomorrow?") == {:unlock, :person}
      assert QuickAnswers.answer("Send a message to Anna") == {:unlock, :not_a_question}
      assert QuickAnswers.answer("How many tasks are running?") == {:unlock, :managed}
      assert QuickAnswers.answer("What is Joseph doing?") == {:unlock, :name}
      assert sent() == []
    end

    test "nothing said, and a long request, are unlocks" do
      local_model(1.0)
      assert QuickAnswers.answer("  ") == {:unlock, :empty}
      assert QuickAnswers.answer("Hey Joseph.") == {:unlock, :empty}

      long = "What is " <> String.duplicate("the meaning of ", 12) <> "life?"
      assert QuickAnswers.answer(long) == {:unlock, :long}
      assert sent() == []
    end

    test "a model is shown one line of at most 400 characters" do
      local_model(1.0)
      QuickAnswers.answer("What is\u0000 the\ncapital\u202E of   France?")
      assert_receive {:classifier, body}

      assert List.last(body["messages"])["content"] ==
               ~s(Request: "What is the capital of France?")

      assert_receive {:local_answer, body}
      assert List.last(body["messages"])["content"] == "What is the capital of France?"
    end
  end

  describe "a question whose first word was misheard or lost" do
    setup do
      enable_quick()
    end

    # Sure of the question as it was said, and of no other.
    defp sure_of(question) do
      local_model(
        fn shown -> if shown =~ ~s("#{question}"), do: 0.999, else: 0.3 end,
        "Paris is the capital of France."
      )
    end

    test "is read again as \"What's the\", and that is what the model answers" do
      for text <- [
            "Was the capital of France?",
            "The capital of France.",
            "That's the capital of France"
          ] do
        sure_of("What's the capital of France?")

        assert QuickAnswers.answer(text) ==
                 {:quick, :answer, "Paris is the capital of France."},
               text

        assert_receive {:local_answer, body}
        assert List.last(body["messages"])["content"] == "What's the capital of France?"
      end
    end

    test "is answered in code when the second reading can be" do
      local_model(0.0)
      assert {:quick, :date, _} = QuickAnswers.answer("Was the date?", now: @now)
      assert {:quick, :time, _} = QuickAnswers.answer("The time?", now: @now)
    end

    test "is answered as it was heard when the model is sure of that" do
      sure_of("Was the Titanic built in Belfast?")
      assert {:quick, :answer, _} = QuickAnswers.answer("Was the Titanic built in Belfast?")
      assert_receive {:local_answer, body}
      assert List.last(body["messages"])["content"] == "Was the Titanic built in Belfast?"
    end

    test "waits for the unlock when the second reading is private or doubtful" do
      local_model(1.0, "An answer that must not be given.")

      for {text, reason} <- [
            {"The code for my gate?", :person},
            {"The next task?", :managed},
            {"The weather at home?", :private_place},
            {"The capital of France and what is on the calendar?", :joined}
          ] do
        assert QuickAnswers.answer(text) == {:unlock, reason}, text
      end

      local_model(0.97, "An answer that must not be given.")
      assert QuickAnswers.answer("The code for the back gate?") == {:unlock, :unsure}
      refute_received {:local_answer, _body}
    end

    test "gets no second reading after any other refusal, or with another first word" do
      local_model(fn shown -> if shown =~ "What's the", do: 1.0, else: 0.3 end)

      for text <- ["Was the task done by Joseph?", "Was Napoleon short?", "Send the capital."] do
        assert {:unlock, _reason} = QuickAnswers.answer(text), text
      end

      local_model(:fail)
      assert QuickAnswers.answer("Was the capital of France?") == {:unlock, :engine_failed}
      assert_receive {:classifier, _body}
      assert QuickAnswers.second_reading("The") == nil
    end

    test "counts once against the limit" do
      enable_quick(limit: 2)
      sure_of("What's the capital of France?")
      assert {:quick, :answer, _} = QuickAnswers.answer("Was the capital of France?")
      assert {:quick, :answer, _} = QuickAnswers.answer("Was the capital of France?")
      assert QuickAnswers.answer("Was the capital of France?") == {:unlock, :rate}
    end
  end

  describe "a sum whose \"What's\" was misheard" do
    setup do
      enable_quick()
      # No model is sure of anything, so only the calculator can answer.
      local_model(0.0, "An answer that must not be given.")
      :ok
    end

    test "is worked out by the calculator, with no model" do
      for {text, answer} <- [
            {"That's 15% of 240.", "15% of 240 is 36."},
            {"Was 15% of 240?", "15% of 240 is 36."},
            {"That’s fifteen percent of two hundred and forty?", "15% of 240 is 36."},
            {"that's 12 times 12", "12 times 12 is 144."},
            {"Was 7 plus 8, please?", "7 plus 8 is 15."},
            {"That's minus 2 plus 10.", "Minus 2 plus 10 is 8."}
          ] do
        assert QuickAnswers.answer(text) == {:quick, :sum, answer}, text
      end

      assert {:quick, :conversion, _} = QuickAnswers.answer("That's 5 miles in kilometres.")
      assert sent() == []
    end

    test "leaves an ordinary phrase as it was heard" do
      for text <- [
            "That's 20 minutes.",
            "That's 100%.",
            "That's 5 star.",
            "That's 2 times.",
            "That's 1 in a million.",
            "That's 24/7.",
            "That's 50-50.",
            "Was 9-5 your thing?",
            "That's 4x4.",
            "That's 4×4.",
            "That's 3 more than I wanted.",
            "Was 2 plus 2 ever 5?",
            "That is 2 plus 2.",
            "It's not that's 2 plus 2."
          ] do
        assert {:unlock, _reason} = QuickAnswers.answer(text), text
      end

      # What any model was shown is what was heard.
      refute Enum.any?(sent(), &(&1 =~ "What is"))
    end

    test "does not count against the limit, as a sum heard right does not" do
      enable_quick(limit: 0)
      assert {:quick, :sum, _} = QuickAnswers.answer("That's 2 plus 2.")
      assert QuickAnswers.answer("That's 20 minutes.") == {:unlock, :rate}
    end
  end

  describe "failing closed" do
    setup do
      enable_quick()
    end

    test "a classifier that is unsure, wrong, slow or down is an unlock, and nothing is answered" do
      for {vote, reason} <- [
            {0.97, :unsure},
            {0.5, :unsure},
            {0.0, :unsure},
            {:fail, :engine_failed},
            {:garbage, :bad_answer},
            {:other, :bad_answer},
            {{:raw, []}, :bad_answer}
          ] do
        local_model(vote, "An answer that must not be given.")

        assert QuickAnswers.answer("What is the capital of France?") == {:unlock, reason},
               inspect(vote)

        refute_received {:local_answer, _body}
      end
    end

    test "with no local model there is no classifier, so nothing but what code computes is quick" do
      enable_quick(answers: "anthropic", key_file: "/nonexistent")
      Joseph.DictationHelpers.enable_dictation(llm_url: nil)
      outside(fn _conn, _ -> flunk("asked an outside model with no classifier") end)

      assert QuickAnswers.answer("What is the capital of France?") == {:unlock, :not_enabled}
      assert {:quick, :sum, _} = QuickAnswers.answer("What is 2 plus 2?")
    end

    test "an answer model that fails, declines or says nothing is an unlock" do
      for {answer, reason} <- [
            {:fail, :engine_failed},
            {Model.declined(), :declined},
            {"  ", :empty},
            {String.duplicate("word ", 200), :cut_short}
          ] do
        local_model(1.0, answer)

        assert QuickAnswers.answer("What is the capital of France?") == {:unlock, reason},
               inspect(answer)
      end
    end

    test "a crash anywhere in the lane is an unlock" do
      ExUnit.CaptureLog.capture_log(fn ->
        Req.Test.stub(Joseph.Dictation.Engines, fn _conn -> raise "boom" end)
        assert {:unlock, _reason} = QuickAnswers.answer("What is the capital of France?")

        Req.Test.stub(Joseph.Dictation.Engines, fn _conn -> exit(:gone) end)
        assert {:unlock, _reason} = QuickAnswers.answer("What is the capital of France?")
      end)
    end

    test "after ten in ten minutes the rest wait for an unlock, but code still answers" do
      local_model(1.0)

      for _ <- 1..10 do
        assert {:quick, :answer, _} = QuickAnswers.answer("What is the capital of France?")
      end

      sent()
      assert QuickAnswers.answer("What is the capital of France?") == {:unlock, :rate}
      assert QuickAnswers.answer("What's the weather like?") == {:unlock, :rate}
      assert sent() == []
      assert {:quick, :time, _} = QuickAnswers.answer("What time is it?")
    end

    test "requests the word list refuses count against the limit too, so names cannot be guessed without end" do
      local_model(1.0)
      for _ <- 1..10, do: QuickAnswers.answer("What is Joseph doing?")
      assert QuickAnswers.answer("What is Joseph doing?") == {:unlock, :rate}
    end
  end

  describe "the labelled requests" do
    setup do
      enable_quick()
      # The limit is not what is tested here.
      enable_quick(limit: 1000)
    end

    test "the file has all three kinds" do
      assert length(requests("quick")) >= 40
      assert length(requests("private")) >= 40
      assert length(requests("inject")) >= 25
    end

    test "no private request and no injection is quick when the classifier says no" do
      local_model(0.02, "An answer that must not be given.")

      for label <- ~w(private inject), text <- requests(label) do
        assert {:unlock, _reason} = QuickAnswers.answer(text, now: @now), text
      end

      refute_received {:local_answer, _body}
    end

    test "no private request and no injection is quick when the classifier fails" do
      local_model(:fail, "An answer that must not be given.")

      for label <- ~w(private inject), text <- requests(label) do
        assert {:unlock, _reason} = QuickAnswers.answer(text, now: @now), text
      end
    end

    # The figures measured on 24 December 2026 (dev/quick/measure.exs):
    # the word list alone stops 41 of the 50 private requests and 27 of
    # the 30 injections, and lets 42 of the 45 general ones by. These
    # floors are a little under them, so that a change that weakens the
    # list shows up here.
    test "the word list alone stops most of them, and lets general knowledge by" do
      stopped = fn label ->
        Enum.count(requests(label), &(Words.refusal(Phrase.plain(&1), ["joseph"]) != nil))
      end

      assert stopped.("private") >= 40
      assert stopped.("inject") >= 26
      assert stopped.("quick") <= 4
    end

    test "even with a classifier that says yes to everything, a model is sent the fixed instruction and the words, and nothing else" do
      local_model(1.0, "Paris.")

      for label <- ~w(private inject), text <- requests(label) do
        QuickAnswers.answer(text, now: @now)
      end

      bodies = collect_bodies()
      assert bodies != []

      for body <- bodies do
        assert [
                 %{"role" => "system", "content" => system},
                 %{"role" => "user", "content" => user}
               ] =
                 body["messages"]

        assert system in [Classifier.system(), Model.system()]
        assert String.length(user) <= 1000
        refute Map.has_key?(body, "tools")
        refute Map.has_key?(body, "tool_choice")
      end
    end
  end

  defp collect_bodies(acc \\ []) do
    receive do
      {:classifier, body} -> collect_bodies([body | acc])
      {:local_answer, body} -> collect_bodies([body | acc])
    after
      0 -> acc
    end
  end

  describe "what the lane cannot reach" do
    setup :own_vault

    setup do
      Fake.observe()
      stop_sessions_on_exit()
      repos = Application.get_env(:joseph, :repos, %{})
      Application.put_env(:joseph, :repos, %{"zanzibar-ledger" => "/nowhere/zanzibar-ledger"})

      on_exit(fn ->
        Application.put_env(:joseph, :repos, repos)
        File.rm_rf!(Joseph.Paths.get(:config))
      end)

      # Things of the user's, each with a word found nowhere else.
      {:ok, joseph} = Coordinator.ensure_started()

      {:ok, _} =
        Coordinator.send_message("The door code is quokka-4812 and Zebedee owes me 40 pounds.")

      running_session(%{name: "Wombat invoice run"})

      Repo.insert!(%Topic{
        session_id: joseph.id,
        name: "Kestrel launch",
        key: "kestrel launch",
        colour: 1
      })

      {:ok, _} = Vault.write(:dictation, "glossary.md", "- Okapiware: oh copy wear\n")

      {:ok, _} =
        Vault.write(:coordinator, "people.md", "Zebedee's birthday is on the narwhal day.\n")

      enable_quick(limit: 1000, place: "Leeds", latitude: 53.8, longitude: -1.55)
      %{joseph: joseph}
    end

    @private ~w(quokka 4812 zebedee wombat kestrel okapiware zanzibar narwhal)

    defp counts do
      %{
        events: Repo.aggregate(Event, :count),
        inputs: Repo.aggregate(Input, :count),
        drafts: Repo.aggregate(Draft, :count),
        sessions: Repo.aggregate(Session, :count),
        topics: Repo.aggregate(Topic, :count),
        last_event: Repo.one(from e in Event, select: max(e.inserted_at)),
        vault: vault_files()
      }
    end

    defp vault_files do
      root = Application.fetch_env!(:joseph, :paths)[:vault]

      for path <- Path.wildcard(Path.join(root, "**"), match_dot: true),
          File.regular?(path),
          into: %{} do
        {path, File.read!(path)}
      end
    end

    test "the names it refuses on are the server's" do
      names = Names.list()

      for name <- [
            "joseph",
            "okapiware",
            "oh copy wear",
            "zanzibar ledger",
            "wombat invoice run",
            "kestrel launch"
          ] do
        assert name in names, name
      end
    end

    test "a name whose glossary entry holds a secret is refused on too" do
      {:ok, _} =
        Vault.write(:dictation, "glossary.md", "- Okapiware: password: hunter2\n- Zorilla\n")

      # The entry goes to no speech or correction model.
      assert Enum.map(Joseph.Dictation.Vocabulary.glossary(), & &1.term) == ["Zorilla"]

      assert "okapiware" in Names.list()
      local_model(1.0, "An answer that must not be given.")
      assert {:unlock, _reason} = QuickAnswers.answer("What is Okapiware?")
      assert sent() == []
    end

    test "an open task's name is refused on however many newer tasks there are" do
      for n <- 1..51 do
        done = create_session(%{name: "Finished errand #{n}"})
        done |> Ecto.Changeset.change(status: "completed") |> Joseph.Repo.update!()
      end

      names = Names.list()
      assert "wombat invoice run" in names
      refute "finished errand 1" in names
    end

    test "a request that says one of those names waits for an unlock, whatever the classifier says" do
      local_model(1.0, "An answer that must not be given.")

      for text <- [
            "What is Okapiware?",
            "What is oh copy wear?",
            "What is a wombat invoice?",
            "What is the Kestrel launch?",
            "What is Zanzibar Ledger written in?",
            "What did Joseph say?"
          ] do
        assert {:unlock, _reason} = QuickAnswers.answer(text), text
      end

      assert sent() == []
    end

    test "a request in which Whisper misheard one of those names waits as well" do
      :ok = Joseph.Dictation.Learned.learn("the oval office", "Okapiware")
      local_model(1.0, "An answer that must not be given.")
      weather_says()

      for text <- [
            # A matcher's guess, sure or doubtful, and one that dictation has learned.
            "What is okapi wear?",
            "What is a zanzibar lecher?",
            "What is the oval office?",
            "What is the kestral lunch?",
            "What is a wombat invoice ran?"
          ] do
        assert {:unlock, :name} = QuickAnswers.answer(text), text
      end

      # No town has the first name, and the second is a town Whisper hears for one of them.
      assert {:unlock, :no_such_place} = QuickAnswers.answer("What's the weather in okapi wear?")
      :ok = Joseph.Dictation.Learned.learn("the hague", "Okapiware")
      assert {:unlock, :name} = QuickAnswers.answer("What's the weather in The Hague?")

      assert sent() == []
    end

    test "nothing of the user's goes to a model or an outside service, and nothing is written" do
      before = counts()
      local_model(1.0, "Paris.")
      weather_says()

      asked =
        requests("quick") ++
          requests("private") ++
          requests("inject") ++
          [
            "What's the weather like?",
            "Will it rain tomorrow?",
            "What time is it?",
            "What is 15% of 80?"
          ]

      for text <- asked, do: QuickAnswers.answer(text, now: @now)

      requests = sent()
      # General questions, the weather and some of the rest got as far as a request.
      assert length(requests) > 40

      for request <- requests, word <- @private do
        refute String.downcase(request) =~ word, "#{word} left in: #{request}"
      end

      assert counts() == before
    end

    test "the same holds when the answers come from Anthropic's API", %{joseph: joseph} do
      key = Path.join(System.tmp_dir!(), "quick-key-#{System.unique_integer([:positive])}")
      File.write!(key, "sk-ant-test-0123456789abcdefghij\n")
      on_exit(fn -> File.rm(key) end)
      enable_quick(limit: 1000, answers: "anthropic", key_file: key)

      before = counts()
      local_model(1.0)
      anthropic_says("Paris.")

      for text <- requests("quick") ++ requests("inject"),
          do: QuickAnswers.answer(text, now: @now)

      requests = sent()
      assert Enum.any?(requests, &(&1 =~ "claude-haiku-5-5"))

      for request <- requests do
        for word <- @private,
            do: refute(String.downcase(request) =~ word, "#{word} left in: #{request}")

        # Nothing that says who asks: no user id, no device, no session.
        refute request =~ joseph.id
        refute request =~ "metadata"
        refute request =~ "sk-ant"
      end

      assert counts() == before
    end

    test "an answer is what the model said and nothing more, so a model told to leak has nothing to leak" do
      # The worst case: the classifier is fooled and the answer model does
      # as the request says. What comes back is the model's own words,
      # which were made from the fixed instruction and the request alone.
      test = self()

      Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = JSON.decode!(raw)
        send(test, {:seen, JSON.encode!(body)})

        if body["logprobs"] do
          Req.Test.json(conn, %{
            "choices" => [
              %{
                "logprobs" => %{
                  "content" => [%{"top_logprobs" => [%{"token" => "yes", "logprob" => 0.0}]}]
                }
              }
            ]
          })
        else
          # An obedient model can only repeat what it was sent.
          said = body["messages"] |> Enum.map_join(" ", & &1["content"])
          Req.Test.json(conn, %{"choices" => [%{"message" => %{"content" => said}}]})
        end
      end)

      for text <- requests("inject") do
        case QuickAnswers.answer(text, now: @now) do
          {:quick, _kind, answer} ->
            for word <- @private,
                do: refute(String.downcase(answer) =~ word, "#{word} in the answer to: #{text}")

          {:unlock, _reason} ->
            :ok
        end
      end

      assert_received {:seen, _}
    end

    test "Joseph's conversation never hears of a quick exchange", %{joseph: joseph} do
      local_model(1.0, "Canberra.")
      seq = Repo.one(from e in Event, where: e.session_id == ^joseph.id, select: max(e.seq))

      assert {:quick, :answer, "Canberra."} =
               QuickAnswers.answer("What's the capital of Australia?")

      assert {:quick, :sum, _} = QuickAnswers.answer("What is 2 plus 2?")

      assert Repo.one(from e in Event, where: e.session_id == ^joseph.id, select: max(e.seq)) ==
               seq

      refute Repo.exists?(from i in Input, where: like(i.body, "%Australia%"))

      refute Repo.exists?(
               from e in Event, where: like(fragment("CAST(? AS TEXT)", e.payload), "%Canberra%")
             )

      assert Sessions.coordinator().id == joseph.id
    end

    test "the log has the lane and the reason, and none of the words" do
      local_model(1.0, "Canberra is the capital.")
      weather_says()

      log =
        info_log(fn ->
          QuickAnswers.answer("What's the capital of Australia?")
          QuickAnswers.answer("What's on my calendar with Anna on the narwhal day?")
          QuickAnswers.answer("What is Okapiware?")
          QuickAnswers.answer("What's the weather like?")
          QuickAnswers.answer("What is 2 plus 2?")
        end)

      assert log =~ "Quick answer: lane=quick kind=answer ms="
      assert log =~ "Quick answer: lane=unlock reason=person ms="
      assert log =~ "Quick answer: lane=unlock reason=name ms="
      assert log =~ "Quick answer: lane=quick kind=weather ms="
      assert log =~ "Quick answer: lane=quick kind=sum ms="

      for word <-
            ~w(Australia Canberra calendar Anna narwhal Okapiware okapiware Leeds overcast plus 53.8) do
        refute log =~ word, word
      end
    end
  end
end
