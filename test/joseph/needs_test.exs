defmodule Joseph.NeedsTest do
  # The "Needs you" list: which messages and tasks are its rows, what
  # takes a row off, and how a question of a conversation that has ended
  # is still answered.
  use Joseph.DataCase

  import Joseph.SessionHelpers, only: [stop_sessions_on_exit: 0]

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Needs
  alias Joseph.Reactions
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Topics

  @options [%{"emoji" => "📦", "label" => "32 MB for both"}, %{"emoji" => "📎", "label" => "20 MB"}]

  setup do
    Fake.observe()
    stop_sessions_on_exit()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{joseph: Sessions.get_session(session.id)}
  end

  defp ask(joseph, text, opts \\ %{}, about \\ []) do
    {:ok, event} = Tasks.notify_user(joseph, text, about, @options, nil, opts)
    event.seq
  end

  # A task of Joseph's that asked a question and waits for the answer.
  defp waiting_task(joseph, name) do
    {:ok, task} = Tasks.start_task(joseph, %{brief: "Tidy the limits", name: name})
    :ok = Sessions.signal(task.id, "turn_started")
    {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Which limit should stay?")
    :ok = Sessions.signal(task.id, "turn_ended")
    assert Sessions.get_session(task.id).status == "waiting_input"
    task
  end

  defp titles, do: Enum.map(Needs.list(), & &1.title)

  describe "a message with buttons" do
    test "is a row with the title Joseph gave, until a button settles it", %{joseph: joseph} do
      seq = ask(joseph, "Two limits differ. Which should stay?", %{title: "Which upload limit?"})

      assert [%{kind: :question, title: "Which upload limit?", seq: ^seq} = row] = Needs.list()
      assert row.text == "Two limits differ. Which should stay?"
      assert Enum.map(row.options, & &1.emoji) == ["📦", "📎"]
      assert row.conversation == nil
      assert Needs.count() == 1

      {:ok, _input} = Reactions.choose(joseph, seq, "📦")

      assert Needs.list() == []
      assert Needs.count() == 0

      assert %{settled: %{settled_how: "answered", answer: "32 MB for both", chosen: "📦"}} =
               Needs.get(joseph.id, seq)
    end

    test "takes its title from the message when Joseph gave none", %{joseph: joseph} do
      ask(joseph, "**Merge** pull request #31? It has two approvals.\n\nSecond paragraph.")
      assert titles() == ["Merge pull request #31?"]
    end

    test "is settled by a reply to it, and a message without buttons is no row", %{
      joseph: joseph
    } do
      {:ok, _} = Tasks.notify_user(joseph, "Started the task.")
      seq = ask(joseph, "Which limit?")
      assert length(Needs.list()) == 1

      {:ok, _input} = Coordinator.send_message("Neither, use 64 MB", %{reply_to: seq})

      assert Needs.list() == []

      assert %{settled: %{settled_how: "replied", answer: "Neither, use 64 MB"}} =
               Needs.get(joseph.id, seq)
    end

    test "a title that is too long is refused, and nothing is sent", %{joseph: joseph} do
      long = String.duplicate("a", Needs.title_length() + 1)

      assert {:error, message} =
               Tools.call(joseph, "notify_user", %{
                 "message" => "Which?",
                 "reactions" => @options,
                 "title" => long
               })

      assert message =~ "Nothing was sent"
      assert Needs.list() == []
    end
  end

  describe "replaces" do
    test "a new question takes the place of the one it names", %{joseph: joseph} do
      first = ask(joseph, "Which limit?", %{title: "First"})

      second =
        ask(joseph, "Which limit, now that 20 MB is gone?", %{title: "Second", replaces: first})

      assert [%{title: "Second", seq: ^second}] = Needs.list()
      assert %{settled: %{settled_how: "replaced"}} = Needs.get(joseph.id, first)
    end

    test "a message without buttons withdraws it, through the tool", %{joseph: joseph} do
      first = ask(joseph, "Which limit?")

      assert {:ok, _} =
               Tools.call(joseph, "notify_user", %{
                 "message" => "No need to choose: the task found the limit in the docs.",
                 "replaces" => first
               })

      assert Needs.list() == []
      assert %{settled: %{settled_how: "withdrawn"}} = Needs.get(joseph.id, first)
    end

    test "a number that is no message of Joseph's is refused", %{joseph: joseph} do
      assert {:error, message} =
               Tasks.notify_user(joseph, "Never mind.", nil, nil, nil, %{replaces: 99_999})

      assert message =~ "Nothing was sent"
    end
  end

  describe "tasks" do
    test "a task that waits is a row, and one with Joseph's question about it", %{joseph: joseph} do
      task = waiting_task(joseph, "upload-limits")

      assert [%{kind: :task, title: "upload-limits", waits: true} = row] = Needs.list()
      assert row.text == "Which limit should stay?"
      assert Needs.count() == 1

      seq = ask(joseph, "The task asks which limit should stay.", %{}, [task.id])

      assert [%{kind: :question, seq: ^seq, waits: true, task: %{id: id}}] = Needs.list()
      assert id == task.id
      assert Needs.count() == 1
    end

    test "a later question about the same task replaces the earlier one", %{joseph: joseph} do
      task = waiting_task(joseph, "upload-limits")
      first = ask(joseph, "Which limit?", %{title: "First"}, [task.id])
      ask(joseph, "Which limit? The tests need one.", %{title: "Second"}, [task.id])

      assert titles() == ["Second"]
      assert %{settled: %{settled_how: "replaced"}} = Needs.get(joseph.id, first)
    end

    test "an answered question stands in for its task until the task carries on", %{
      joseph: joseph
    } do
      task = waiting_task(joseph, "upload-limits")
      seq = ask(joseph, "Which limit?", %{}, [task.id])
      {:ok, _} = Reactions.choose(joseph, seq, "📦")

      # The answer is on its way to the task, which is no row meanwhile.
      assert Sessions.get_session(task.id).status == "waiting_input"
      assert Needs.list() == []
      assert Needs.count() == 0

      {:ok, _} = Sessions.send_input(task.id, %{body: "32 MB", sender: "session/#{joseph.id}"})
      :ok = Sessions.signal(task.id, "turn_started")
      {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "And the other limit?")
      :ok = Sessions.signal(task.id, "turn_ended")

      assert [%{kind: :task, text: "And the other limit?"}] = Needs.list()
      assert Needs.count() == 1
    end

    test "the answer reaching the task, or its archive, settles the question", %{joseph: joseph} do
      task = waiting_task(joseph, "upload-limits")
      seq = ask(joseph, "Which limit?", %{}, [task.id])

      {:ok, _} = Sessions.send_input(task.id, %{body: "32 MB", sender: "session/#{joseph.id}"})
      :ok = Sessions.signal(task.id, "turn_started")

      assert Needs.list() == []
      assert %{settled: %{settled_how: "task"}} = Needs.get(joseph.id, seq)

      # A question asked while the task worked stays until the task is archived.
      later = ask(joseph, "Merge its pull request?", %{}, [task.id])
      assert [%{seq: ^later, waits: false}] = Needs.list()

      {:ok, _} = Tasks.cancel_task(joseph, task.id)
      {:ok, _} = Tasks.archive_task(joseph, task.id)
      assert Needs.list() == []
    end
  end

  describe "after a new conversation" do
    setup %{joseph: joseph} do
      seq =
        ask(joseph, "Two limits differ.\n\nWhich should stay?", %{title: "Which upload limit?"})

      {:ok, next} = Coordinator.restart()
      :ok = Sessions.signal(next.id, "ready")
      %{seq: seq, next: Sessions.get_session(next.id), earlier: Sessions.get_session(joseph.id)}
    end

    test "the question stays, and says which conversation it is in", %{
      joseph: joseph,
      seq: seq
    } do
      number = joseph.conversation
      assert [%{seq: ^seq, conversation: ^number, title: "Which upload limit?"}] = Needs.list()
    end

    test "a button's answer reaches the conversation in use once, with the question", %{
      earlier: earlier,
      next: next,
      seq: seq
    } do
      {:ok, input} = Reactions.choose(earlier, seq, "📦", %{device: "a-device"})

      assert input.session_id == next.id

      assert input.body ==
               ~s(<joseph-reply-to message_id="#{seq}" conversation="earlier">) <>
                 "Two limits differ. Which should stay?</joseph-reply-to>\n\n📦 32 MB for both"

      assert Needs.list() == []
      assert %{settled: %{settled_how: "answered", chosen: "📦"}} = Needs.get(earlier.id, seq)

      # A second tap, from a page that still shows the row, sends nothing.
      assert {:error, {:already_answered, _}} = Reactions.choose(earlier, seq, "📎")

      inputs =
        for %{type: "input_queued", sender: "user"} = event <- Sessions.list_events(next.id),
            do: event

      assert length(inputs) == 1
      # The earlier conversation is as it ended, and the reply files nothing.
      assert Topics.of_messages(next.id, [hd(inputs).seq]) == %{}
    end

    test "a typed reply reaches it too, and an unknown emoji does not", %{
      earlier: earlier,
      next: next,
      seq: seq
    } do
      assert {:error, :not_offered} = Reactions.choose(earlier, seq, "🚀")

      {:ok, input} =
        Coordinator.send_message("Keep both", %{reply_to: %{session: earlier.id, message: seq}})

      assert input.session_id == next.id
      assert input.body =~ ~s(conversation="earlier">Two limits differ.)
      assert String.ends_with?(input.body, "Keep both")

      assert %{settled: %{settled_how: "replied", answer: "Keep both"}} =
               Needs.get(earlier.id, seq)
    end
  end

  # What the server told Joseph's conversation `id`.
  defp told(id) do
    for %{type: "input_queued", sender: "server", payload: payload} <- Sessions.list_events(id),
        do: payload["body"]
  end

  defp days(count), do: DateTime.add(DateTime.utc_now(), count, :day)
  defp check(at), do: Needs.check(at, fn note, _opts -> send(self(), {:pushed, note}) end)

  describe "Later" do
    test "a question with a date is outside the count until the date", %{joseph: joseph} do
      at = days(3) |> DateTime.to_naive() |> NaiveDateTime.to_iso8601() |> String.slice(0, 16)
      later = %{"at" => at}
      seq = ask(joseph, "Renew the certificate.", %{title: "Renew the certificate", later: later})

      assert [%{seq: ^seq, later: %{until: until, words: nil, default: nil}}] = Needs.list()
      assert Needs.count() == 0
      assert DateTime.diff(until, days(3), :minute) in -1..0

      check(days(2))
      assert [%{later: %{}}] = Needs.list()
      refute_received {:pushed, _}

      check(days(4))
      assert [%{seq: ^seq, later: nil, at: back}] = Needs.list()
      assert DateTime.diff(back, days(4)) in -1..1
      assert Needs.count() == 1
      assert_received {:pushed, %{title: "Back in Needs you", body: "Renew the certificate"}}
    end

    test "a row comes back when its task ends, or when the user says Now", %{joseph: joseph} do
      {:ok, task} = Tasks.start_task(joseph, %{brief: "Import the songs", name: "song-import"})

      ask(joseph, "Listen to the result.", %{
        later: %{"task" => task.id, "when" => "when you have headphones"}
      })

      assert [%{id: id, later: %{task: "song-import", words: "you have headphones"}}] =
               Needs.list()

      # Without a date the row is looked at again after two weeks.
      check(days(13))
      assert Needs.count() == 0

      {:ok, _} = Tasks.cancel_task(joseph, task.id)
      check(DateTime.utc_now())
      assert [%{later: nil}] = Needs.list()

      ask(joseph, "Try the microphone.", %{later: %{"when" => "you are at your desk"}})
      [%{id: other}] = Enum.filter(Needs.list(), & &1.later)
      Needs.subscribe()
      assert Needs.now(id) == nil
      assert Needs.now(other) == :ok
      assert_received {:needs_changed, []}
      assert Needs.count() == 2
    end

    test "what later takes is checked, and nothing is sent otherwise", %{joseph: joseph} do
      for {args, error} <- [
            {%{"later" => %{"at" => "tomorrow"}}, "later.at must be"},
            {%{"later" => %{"at" => "2020-01-04T09:00"}}, "later.at must be"},
            {%{"later" => %{"task" => joseph.id}}, "later.task is not"},
            {%{"later" => %{}}, "later must be an object"},
            {%{"later" => %{"when" => "it rains"}, "default" => "wait"},
             "cannot be given with default"},
            {%{"later" => %{"when" => "it rains"}, "reactions" => []}, "give reactions"}
          ] do
        args = Map.merge(%{"message" => "Look at the roof.", "reactions" => @options}, args)
        assert {:error, message} = Tools.call(joseph, "notify_user", args)
        assert message =~ error
        assert message =~ "Nothing was sent."
      end

      assert Needs.list() == []
    end
  end

  describe "an optional question" do
    test "lapses after seven days, and Joseph is told once", %{joseph: joseph} do
      seq = ask(joseph, "Which blue?", %{title: "Which blue?", default: "It stays as it is."})

      assert [%{later: %{default: "It stays as it is.", until: until}}] = Needs.list()
      assert DateTime.diff(until, days(7)) in -2..0
      assert Needs.count() == 0

      Needs.subscribe()
      check(days(6))
      assert Needs.closed(joseph.id, seq) == nil

      check(days(8))
      check(days(9))
      assert Needs.list() == []
      conversation = joseph.id
      assert_received {:needs_changed, [{^conversation, ^seq}]}
      refute_received {:pushed, _}

      assert %{settled_how: "lapsed", default: "It stays as it is."} =
               Needs.closed(joseph.id, seq)

      assert [text] = told(joseph.id)
      assert text =~ "Go on with the default of each"
      assert text =~ "Which blue? (asked"
      # What lapsed is on Joseph's list for two weeks.
      assert {:ok, %{list: list}} = Tools.call(joseph, "needs_you", %{})
      assert list =~ "Which blue?"
      assert list =~ "lapsed 20"
    end

    test "is answered like any other", %{joseph: joseph} do
      seq = ask(joseph, "Which blue?", %{default: "It stays as it is."})
      {:ok, _input} = Reactions.choose(joseph, seq, "📦")
      check(days(8))
      assert told(joseph.id) == []
      assert Needs.closed(joseph.id, seq) == nil
    end
  end

  describe "the timed look" do
    test "gives a task its row back when Joseph did not pass the answer on", %{joseph: joseph} do
      task = waiting_task(joseph, "upload-limits")
      seq = ask(joseph, "Which limit?", %{}, [task.id])
      {:ok, _} = Reactions.choose(joseph, seq, "📦")

      check(DateTime.add(DateTime.utc_now(), 5, :minute))
      assert Needs.list() == []

      check(DateTime.add(DateTime.utc_now(), 11, :minute))
      assert [%{kind: :task, text: "Which limit should stay?"}] = Needs.list()
      assert told(joseph.id) == []
    end

    test "reminds Joseph once a week of rows older than two weeks", %{joseph: joseph} do
      ask(joseph, "Which limit?", %{title: "Which upload limit?"})
      ask(joseph, "Which blue?", %{title: "Which blue?", later: %{"when" => "you are back"}})

      check(days(0))
      assert told(joseph.id) == []

      Repo.update_all(Joseph.Needs.Need, set: [inserted_at: days(-15)])
      check(days(0))
      check(days(1))
      assert [text] = told(joseph.id)
      assert text =~ "more than 14 days"
      assert text =~ "Which upload limit?"
      # A row in Later is not looked at.
      refute text =~ "Which blue?"

      check(days(8))
      assert [_, _] = told(joseph.id)
    end
  end

  describe "the limit" do
    test "a thirteenth question is refused with the twelve, and nothing is dropped", %{
      joseph: joseph
    } do
      for n <- 1..12, do: ask(joseph, "Question #{n}?", %{title: "Question #{n}?"})
      args = %{"message" => "One more?", "reactions" => @options}

      assert {:error, message} = Tools.call(joseph, "notify_user", args)
      assert message =~ "holds 12 questions of yours"
      assert message =~ "nothing was sent"
      assert message =~ "Question 1? (asked"
      assert message =~ "Question 12?"
      assert Needs.count() == 12

      # A message without buttons, one for later, one in place of another
      # and one about a task that waits all go through.
      assert {:ok, _} = Tools.call(joseph, "notify_user", %{"message" => "A note."})
      later = Map.put(args, "later", %{"when" => "there is time"})
      assert {:ok, _} = Tools.call(joseph, "notify_user", later)
      %{seq: seq} = Enum.find(Needs.list(), &(&1.later == nil))
      assert {:ok, _} = Tools.call(joseph, "notify_user", Map.put(args, "replaces", seq))
      task = waiting_task(joseph, "upload-limits")
      assert {:ok, _} = Tools.call(joseph, "notify_user", Map.put(args, "about", [task.id]))
      assert Needs.count() == 13
    end
  end

  describe "needs_you" do
    test "lists, settles and moves a question, also one of an earlier conversation", %{
      joseph: joseph
    } do
      seq = ask(joseph, "Which limit?", %{title: "Which upload limit?"})
      ask(joseph, "Which blue?", %{title: "Which blue?", default: "It stays as it is."})
      [%{id: blue}, %{id: id}] = Needs.list() |> Enum.sort_by(& &1.title)

      {:ok, next} = Coordinator.restart()
      :ok = Sessions.signal(next.id, "ready")
      next = Sessions.get_session(next.id)

      # The new conversation is told of what the earlier one left.
      assert [text] = told(next.id)
      assert text =~ "Earlier conversations left these questions"
      assert text =~ "- #{id}: Which upload limit? (asked"

      assert {:ok, %{list: list}} = Tools.call(next, "needs_you", %{})
      assert list =~ "- #{id}: Which upload limit?"
      assert list =~ "then It stays as it is.)"

      later = %{"when" => "the audit is done"}
      assert {:ok, %{list: list}} = Tools.call(next, "needs_you", %{"id" => id, "later" => later})
      assert list =~ "or when the audit is done"
      assert Needs.count() == 0

      assert {:ok, _} = Tools.call(next, "needs_you", %{"id" => id, "later" => "now"})
      assert Needs.count() == 1

      settle = %{"id" => id, "settle" => "The user said 32 MB in a message."}
      assert {:ok, %{list: list}} = Tools.call(next, "needs_you", settle)
      refute list =~ "Which upload limit?"
      assert %{settled_how: "settled"} = Needs.closed(joseph.id, seq)
      assert [%{later: %{}}] = Needs.list()

      # A settled question, an optional one and a change that says nothing.
      for args <- [settle, %{"id" => blue, "later" => later}, %{"id" => blue}] do
        assert {:error, message} = Tools.call(next, "needs_you", args)
        assert message =~ "Nothing was changed."
      end
    end
  end
end
