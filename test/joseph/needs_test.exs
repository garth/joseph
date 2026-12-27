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
      inputs = Enum.filter(Sessions.list_events(next.id), &(&1.type == "input_queued"))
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
end
