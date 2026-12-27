defmodule Joseph.ReactionsTest do
  use Joseph.DataCase

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Push.Notifier
  alias Joseph.Reactions
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Input}
  alias Joseph.Tasks

  setup do
    Fake.observe()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{session: session}
  end

  defp events(session, type) do
    for %{type: ^type} = event <- Sessions.list_events(session.id), do: event
  end

  defp notes(session) do
    for event <- events(session, "user_notified"),
        do: {event.payload["message"], event.payload["source"]}
  end

  defp joseph(session), do: Sessions.get_session(session.id)

  # notify_user gives back only the message's seq; the event is in the log.
  defp stored(session, seq),
    do: Enum.find(Sessions.list_events(session.id), &(&1.seq == seq))

  describe "emoji/1" do
    test "takes one emoji, whatever it is made of" do
      for emoji <- [
            "👍",
            "👎",
            "✅",
            "❌",
            "🎉",
            # A plain heart, and the same asked for in colour.
            "❤",
            "❤️",
            # A skin tone.
            "👍🏽",
            # Several joined into one.
            "👨‍👩‍👧",
            "🏳️‍🌈",
            "🧑‍💻",
            # Flags: two regional indicators, and one spelt out in tags.
            "🇬🇧",
            "🏴󠁧󠁢󠁳󠁣󠁴󠁿",
            # A keycap.
            "1️⃣"
          ] do
        assert Reactions.emoji(emoji) == {:ok, emoji}, "#{emoji} was refused"
      end
    end

    test "drops the white space around it" do
      assert Reactions.emoji(" 👍\n") == {:ok, "👍"}
    end

    test "refuses text, more than one emoji and nothing at all" do
      for other <- [
            "",
            " ",
            "ok",
            "a",
            "1",
            "+1",
            "é",
            ":thumbsup:",
            "👍👍",
            "👍 👎",
            "👍 yes",
            "→",
            "🇬"
          ] do
        assert Reactions.emoji(other) == :error, "#{inspect(other)} was taken"
      end

      assert Reactions.emoji(nil) == :error
      assert Reactions.emoji(1) == :error
      assert Reactions.emoji(<<0xFF, 0xFE>>) == :error
    end
  end

  describe "options/1" do
    test "takes emoji alone and emoji with labels" do
      assert Reactions.options(nil) == {:ok, []}
      assert Reactions.options([]) == {:ok, []}

      assert Reactions.options(["👍", %{"emoji" => "👎", "label" => " No,  thanks "}]) ==
               {:ok, [%{emoji: "👍", label: nil}, %{emoji: "👎", label: "No, thanks"}]}

      assert Reactions.options([%{"emoji" => "👍", "label" => ""}]) ==
               {:ok, [%{emoji: "👍", label: nil}]}
    end

    test "refuses too many, a repeat, anything that is not one emoji, and a long label" do
      assert {:error, message} = Reactions.options(["👍", "👎", "✅", "❌", "🎉"])
      assert message =~ "4 options at most"

      assert {:error, message} = Reactions.options(["👍", "👍"])
      assert message =~ "same emoji twice"

      assert {:error, message} = Reactions.options(["👍", "yes"])
      assert message =~ ~s("yes" is not one)

      assert {:error, message} = Reactions.options(["👍👎"])
      assert message =~ "single emoji"

      assert {:error, _} = Reactions.options([%{"label" => "Yes"}])
      assert {:error, _} = Reactions.options("👍")

      assert {:error, message} =
               Reactions.options([%{"emoji" => "👍", "label" => String.duplicate("long ", 20)}])

      assert message =~ "too long"

      assert {:error, _} = Reactions.options([%{"emoji" => "👍", "label" => 1}])
    end
  end

  # A private key, which its rule finds only with its last line, so a cut
  # at 200 characters leaves the start of its body unmasked.
  defp private_key do
    body = for _ <- 1..12, do: Base.encode64(:crypto.strong_rand_bytes(48))

    {Enum.join(
       ["-----BEGIN RSA PRIVATE KEY-----" | body] ++ ["-----END RSA PRIVATE KEY-----"],
       "\n"
     ), body}
  end

  describe "react_to_user" do
    # Review of PR #172, finding 5: the quote was cut at 200 characters
    # before the tool masked it.
    test "quotes the user's message masked whole, and only then cut", %{session: session} do
      {key, body} = private_key()
      {:ok, _} = Coordinator.send_message("My key:\n" <> key)

      assert {:ok, %{event: %{payload: %{"quote" => quote}}}} =
               Tools.call(joseph(session), "react_to_user", %{"emoji" => "👍"})

      assert quote == "My key: [private key redacted]"
      [stored] = events(session, "reacted_to_user")
      assert stored.payload["quote"] == quote
      for line <- body, do: refute(quote =~ String.slice(line, 0, 16))
    end

    test "puts one emoji on the user's latest message, as an event", %{session: session} do
      {:ok, _} = Coordinator.send_message("Archive the finished tasks")

      assert {:ok, %{event: event}} =
               Tools.call(joseph(session), "react_to_user", %{"emoji" => "👍"})

      assert %{type: "reacted_to_user", payload: payload} = event
      [message] = events(session, "input_queued")

      assert payload == %{
               "emoji" => "👍",
               "message" => message.seq,
               "quote" => "Archive the finished tasks",
               # The message had no topic yet, so it takes the default.
               "topics" => ["General"],
               "topics_source" => "default"
             }

      assert event.sender == "session/" <> session.id
      assert Reactions.target(event) == {message.seq, %{emoji: "👍", label: nil}}
      assert [stored] = events(session, "reacted_to_user")

      assert Reactions.of(Sessions.list_events(session.id)) == %{
               message.seq => %{emoji: "👍", label: nil}
             }

      assert stored.payload == payload
    end

    test "is one of Joseph's tools and none of a task's", %{session: session} do
      {:ok, task} = Tasks.start_task(session, %{brief: "a"})

      assert "react_to_user" in Enum.map(Tools.list(joseph(session)), & &1.name)
      refute "react_to_user" in Enum.map(Tools.list(task), & &1.name)
      assert Tools.call(task, "react_to_user", %{"emoji" => "👍"}) == :unknown_tool
    end

    test "refuses anything but one emoji, with words Joseph can act on", %{session: session} do
      {:ok, _} = Coordinator.send_message("Thanks")

      for other <- ["ok", "👍👍", "👍 done", ""] do
        assert {:error, message} =
                 Tools.call(joseph(session), "react_to_user", %{"emoji" => other})

        assert message =~ "must be a single emoji"
        assert message =~ "Nothing was sent"
      end

      assert {:error, message} = Tools.call(joseph(session), "react_to_user", %{})
      assert message =~ "emoji"
      assert {:error, _} = Tools.call(joseph(session), "react_to_user", %{"emoji" => 1})

      assert events(session, "reacted_to_user") == []
    end

    test "refuses when the user has sent nothing", %{session: session} do
      assert {:error, message} = Tools.call(joseph(session), "react_to_user", %{"emoji" => "👍"})
      assert message =~ "no message from the user"

      # A report from a task is no message from the user.
      {:ok, task} = Tasks.start_task(session, %{brief: "a"})
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
      assert {:error, _} = Tools.call(joseph(session), "react_to_user", %{"emoji" => "👍"})
    end

    test "goes on the latest message Joseph has been given, not one still waiting",
         %{session: session} do
      {:ok, %Input{state: "delivered"}} = Coordinator.send_message("First")
      # Joseph is in a turn and this harness takes nothing during one.
      {:ok, %Input{state: "queued"}} = Coordinator.send_message("Second")

      {:ok, event} = Reactions.react_to_user(joseph(session), "👍")
      assert event.payload["quote"] == "First"

      # The turn ends, the second message is delivered, and it is the latest.
      :ok = Sessions.signal(session.id, "turn_ended", nil)
      {:ok, event} = Reactions.react_to_user(joseph(session), "🎉")
      assert event.payload["quote"] == "Second"
    end

    test "a second reaction on the same message replaces the first", %{session: session} do
      {:ok, _} = Coordinator.send_message("Thanks")
      {:ok, _} = Reactions.react_to_user(joseph(session), "👍")
      {:ok, _} = Reactions.react_to_user(joseph(session), "🙏")

      [message] = events(session, "input_queued")

      assert Reactions.of(Sessions.list_events(session.id)) == %{
               message.seq => %{emoji: "🙏", label: nil}
             }
    end

    test "sends no push notification", %{session: session} do
      {:ok, _} = Coordinator.send_message("Thanks")
      {:ok, event} = Reactions.react_to_user(joseph(session), "👍")

      assert Notifier.notification(event) == nil
      assert Notifier.seen_in(event) == []
    end
  end

  describe "a turn that ends with a reaction" do
    defp end_turn(session, text \\ "Acknowledged with a thumbs up.") do
      :ok = Sessions.signal(session.id, "turn_ended", %{"last_assistant_message" => text})
    end

    test "shows the user the reaction and nothing else", %{session: session} do
      {:ok, _} = Coordinator.send_message("Archive the finished tasks")
      {:ok, _} = Reactions.react_to_user(joseph(session), "👍")
      end_turn(session)

      assert notes(session) == []
      assert [_] = events(session, "reacted_to_user")

      # The next turn is judged on its own.
      {:ok, _} = Coordinator.send_message("And what is running?")
      end_turn(session, "Nothing is running.")
      assert notes(session) == [{"Nothing is running.", "reply"}]
    end

    test "can have a message as well", %{session: session} do
      {:ok, _} = Coordinator.send_message("Fix the login page")
      {:ok, _} = Reactions.react_to_user(joseph(session), "👍")
      {:ok, _} = Tasks.notify_user(joseph(session), "Started fix-login.")
      end_turn(session)

      assert notes(session) == [{"Started fix-login.", nil}]
      assert [_] = events(session, "reacted_to_user")
    end

    test "counts for a message that arrived during the turn", %{session: session} do
      Fake.mid_turn(true)
      {:ok, _} = Coordinator.send_message("Fix the login page")
      {:ok, _} = Tasks.notify_user(joseph(session), "Started fix-login.")
      {:ok, %Input{state: "sent"}} = Coordinator.send_message("Thanks")
      {:ok, event} = Reactions.react_to_user(joseph(session), "👍")
      end_turn(session)

      assert event.payload["quote"] == "Thanks"
      assert notes(session) == [{"Started fix-login.", nil}]
    end

    test "does not stand in for what a task's report calls for", %{session: session} do
      {:ok, _} = Coordinator.send_message("Fix the login page")
      {:ok, _} = Tasks.notify_user(joseph(session), "Started fix-login.")
      end_turn(session)

      # The task reports, which starts a turn that no message from the
      # user began.
      {:ok, task} = Tasks.start_task(joseph(session), %{brief: "a", name: "fix-login"})
      {:ok, _} = Tasks.complete_task(task, %{outcome: "fixed"})
      {:ok, _} = Reactions.react_to_user(joseph(session), "✅")
      end_turn(session, "fix-login is done: the page loads again.")

      assert notes(session) == [
               {"Started fix-login.", nil},
               {"fix-login is done: the page loads again.", "reply"}
             ]
    end
  end

  describe "notify_user with reactions" do
    test "keeps the options in the event", %{session: session} do
      assert {:ok, %{seq: seq}} =
               Tools.call(joseph(session), "notify_user", %{
                 "message" => "Merge pull request #31?",
                 "reactions" => [
                   %{"emoji" => "👍", "label" => "Yes"},
                   %{"emoji" => "👎", "label" => "No"}
                 ]
               })

      event = stored(session, seq)

      assert event.payload["reactions"] == [
               %{"emoji" => "👍", "label" => "Yes"},
               %{"emoji" => "👎", "label" => "No"}
             ]

      assert Reactions.offered(event) == [
               %{emoji: "👍", label: "Yes"},
               %{emoji: "👎", label: "No"}
             ]

      # A message without options offers none, and says nothing of them.
      assert {:ok, %{seq: plain_seq}} =
               Tools.call(joseph(session), "notify_user", %{"message" => "Done."})

      plain = stored(session, plain_seq)

      refute Map.has_key?(plain.payload, "reactions")
      assert Reactions.offered(plain) == []
    end

    test "refuses options that are not valid, and sends nothing", %{session: session} do
      for reactions <- [["👍", "👎", "✅", "❌", "🎉"], ["yes", "no"], ["👍👎"], ["👍", "👍"], "👍"] do
        assert {:error, message} =
                 Tools.call(joseph(session), "notify_user", %{
                   "message" => "Merge it?",
                   "reactions" => reactions
                 })

        assert message =~ "Nothing was sent"
      end

      assert notes(session) == []
    end
  end

  describe "choose/4" do
    setup %{session: session} do
      {:ok, question} =
        Tasks.notify_user(
          joseph(session),
          "Merge pull request #31?\n\nIt has two approvals.",
          nil,
          [
            %{"emoji" => "👍", "label" => "Yes"},
            "👎"
          ]
        )

      %{question: question}
    end

    test "sends the choice to Joseph as an input from the user, naming the emoji and the message",
         %{session: session, question: question} do
      assert {:ok, %Input{} = input} =
               Reactions.choose(joseph(session), question.seq, "👍", %{device: "a-device"})

      assert input.sender == "user"
      assert input.device == "a-device"
      assert input.state == "delivered"

      # What Joseph reads: a JSON object, as a report is, with the type first.
      assert String.starts_with?(input.body, "{\n  \"type\": \"user_reaction\"")

      assert Jason.decode!(input.body) == %{
               "type" => "user_reaction",
               "emoji" => "👍",
               "label" => "Yes",
               "message_id" => question.seq,
               "message" => "Merge pull request #31? It has two approvals."
             }

      # It went the way a typed message goes: into the queue and to the agent.
      id = session.id
      assert_received {:harness, :send, ^id, body}
      assert body == input.body

      event = List.last(events(session, "input_queued"))
      assert event.sender == "user"
      assert event.device == "a-device"

      assert event.payload["reaction"] == %{
               "emoji" => "👍",
               "label" => "Yes",
               "message" => question.seq
             }

      assert Reactions.reaction?(event)
      assert Reactions.target(event) == {question.seq, %{emoji: "👍", label: "Yes"}}
    end

    test "leaves the label out when the option has none", %{session: session, question: question} do
      {:ok, input} = Reactions.choose(joseph(session), question.seq, "👎")

      assert Jason.decode!(input.body) == %{
               "type" => "user_reaction",
               "emoji" => "👎",
               "message_id" => question.seq,
               "message" => "Merge pull request #31? It has two approvals."
             }
    end

    # Review of PR #172, finding 5: the body quoted the stored message and
    # the label as they were.
    test "quotes the message and the label masked", %{session: session} do
      {key, body} = private_key()

      {:ok, question} =
        Tasks.notify_user(joseph(session), "Use this key?\n" <> key, nil, [
          %{"emoji" => "👍", "label" => "pw:hunter2"}
        ])

      {:ok, input} = Reactions.choose(joseph(session), question.seq, "👍")
      decoded = Jason.decode!(input.body)

      assert decoded["message"] == "Use this key? [private key redacted]"
      refute decoded["label"] =~ "hunter2"
      for line <- body, do: refute(input.body =~ String.slice(line, 0, 16))
    end

    test "quotes only the beginning of a long message", %{session: session} do
      {:ok, question} =
        Tasks.notify_user(joseph(session), String.duplicate("word ", 100) <> "Go on?", nil, ["👍"])

      {:ok, input} = Reactions.choose(joseph(session), question.seq, "👍")
      %{"message" => quoted} = Jason.decode!(input.body)

      assert String.length(quoted) == 201
      assert String.ends_with?(quoted, "…")
    end

    test "refuses an emoji the message does not offer", %{session: session, question: question} do
      assert Reactions.choose(joseph(session), question.seq, "🎉") == {:error, :not_offered}
      assert Reactions.choose(joseph(session), question.seq, "yes") == {:error, :not_offered}
      assert Sessions.list_inputs(session.id) == []
    end

    test "refuses a message that offers nothing, and anything that is no message of Joseph's",
         %{session: session} do
      {:ok, plain} = Tasks.notify_user(joseph(session), "Done.")
      {:ok, _} = Coordinator.send_message("Thanks")
      [typed] = events(session, "input_queued")

      assert Reactions.choose(joseph(session), plain.seq, "👍") == {:error, :not_offered}
      assert Reactions.choose(joseph(session), typed.seq, "👍") == {:error, :not_offered}
      assert Reactions.choose(joseph(session), 9_999, "👍") == {:error, :not_offered}
      assert [%Input{body: "Thanks"}] = Sessions.list_inputs(session.id)
    end

    test "takes one choice for a message, and that one is final",
         %{session: session, question: question} do
      {:ok, input} = Reactions.choose(joseph(session), question.seq, "👍")

      # The same choice again changes nothing and sends nothing.
      assert {:ok, again} = Reactions.choose(joseph(session), question.seq, "👍")
      assert again.seq == input.seq

      # Another choice is refused.
      assert Reactions.choose(joseph(session), question.seq, "👎") ==
               {:error, {:already_answered, "👍"}}

      assert [_] = Sessions.list_inputs(session.id)

      assert Reactions.of(Sessions.list_events(session.id)) == %{
               question.seq => %{emoji: "👍", label: "Yes"}
             }
    end

    test "each message has a choice of its own", %{session: session, question: question} do
      {:ok, other} = Tasks.notify_user(joseph(session), "And delete the branch?", nil, ["👍", "👎"])

      {:ok, _} = Reactions.choose(joseph(session), question.seq, "👍")
      {:ok, _} = Reactions.choose(joseph(session), other.seq, "👎")

      assert Reactions.of(Sessions.list_events(session.id)) == %{
               question.seq => %{emoji: "👍", label: "Yes"},
               other.seq => %{emoji: "👎", label: nil}
             }
    end

    test "the options stay open after an answer in words", %{session: session, question: question} do
      {:ok, _} = Coordinator.send_message("Let me look at it first")
      assert {:ok, _} = Reactions.choose(joseph(session), question.seq, "👍")
    end

    # The question is still on the "Needs you" list, so its answer goes to
    # the conversation in use, as a reply that carries the question.
    test "goes to the conversation in use once the one it was asked in has ended", %{
      session: session,
      question: question
    } do
      {:ok, _} = Sessions.cancel(session.id)

      assert {:ok, input} = Reactions.choose(joseph(session), question.seq, "👍")
      assert input.session_id == Sessions.coordinator().id
      assert input.session_id != session.id
      assert input.body =~ ~s(conversation="earlier")
      assert String.ends_with?(input.body, "👍 Yes")

      assert {:error, {:already_answered, _}} =
               Reactions.choose(joseph(session), question.seq, "👎")
    end

    test "starts a turn in which Joseph can answer with a message", %{
      session: session,
      question: question
    } do
      {:ok, _} = Reactions.choose(joseph(session), question.seq, "👍")
      assert Sessions.get_session(session.id).status == "running"

      # A reaction from the user is not a message Joseph can react to.
      assert {:error, message} = Tools.call(joseph(session), "react_to_user", %{"emoji" => "👍"})
      assert message =~ "no message from the user"
    end

    test "explains a refusal in words for the user" do
      assert Reactions.explain(:not_offered) =~ "not one of the choices"
      assert Reactions.explain({:already_answered, "👍"}) =~ "already been answered with 👍"
      assert Reactions.explain({:not_accepting_input, "cancelled"}) =~ "has ended"
      assert Reactions.explain(:anything) =~ "could not be sent"
    end
  end

  test "an event that is no reaction has no target" do
    assert Reactions.target(%Event{type: "user_notified", payload: %{"message" => "Hi"}}) == nil
    assert Reactions.target(%Event{type: "input_queued", sender: "user", payload: %{}}) == nil
    refute Reactions.reaction?(%Event{type: "input_queued", payload: %{"body" => "Hi"}})
  end

  test "Joseph's instructions say when to react, when to offer options and what a reaction is" do
    instructions = Coordinator.instructions()

    assert instructions =~
             "neither called notify_user nor answered the user's message with react_to_user"

    assert instructions =~ "A reaction never stands in for the summary of a task"
    assert instructions =~ "give notify_user a reactions list"
    assert instructions =~ "JSON object of type user_reaction"
    assert Coordinator.opening() =~ "react_to_user is the answer instead"
  end
end
