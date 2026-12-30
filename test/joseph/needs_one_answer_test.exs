defmodule Joseph.NeedsOneAnswerTest do
  # One matter takes one answer, the answer is about what the user was
  # shown, and nothing is sent again or passed on by a guess.
  use Joseph.DataCase

  import Joseph.SessionHelpers, only: [stop_sessions_on_exit: 0]

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.Needs
  alias Joseph.Reactions
  alias Joseph.Sessions
  alias Joseph.Sessions.CrashBudget
  alias Joseph.Sessions.Server
  alias Joseph.Tasks

  @options [%{"emoji" => "✅", "label" => "Merge it"}, %{"emoji" => "✋", "label" => "Wait"}]
  @url "https://github.com/example/songs/pull/12"
  @head String.duplicate("a1", 20)
  @next String.duplicate("b2", 20)

  setup do
    Fake.observe()
    stop_sessions_on_exit()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{joseph: Sessions.get_session(session.id)}
  end

  defp ask(joseph, text, about \\ []) do
    {:ok, event} = Tasks.notify_user(joseph, text, about, @options)
    event.seq
  end

  # A task of Joseph's that has its first turn behind it.
  defp task(joseph) do
    {:ok, task} = Tasks.start_task(joseph, %{brief: "Tidy the limits", name: "limits"})
    :ok = Sessions.signal(task.id, "turn_started")
    task
  end

  defp asks(task, question) do
    {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), question)
    :ok = Sessions.signal(task.id, "turn_ended")
    Sessions.open_question(Sessions.get_session(task.id)).seq
  end

  # A task that has ended with a pull request, and what GitHub says of it.
  defp ended_with_pull(joseph) do
    task = task(joseph)

    {:ok, _} =
      Tasks.complete_task(Sessions.get_session(task.id), %{outcome: "Done", pr_url: @url})

    :ok = Sessions.signal(task.id, "turn_ended")
    task
  end

  defp github(answer), do: Needs.pull_requests(DateTime.utc_now(), [], fn @url -> answer end)

  # What the user said, as it was sent to `session`.
  defp sent(session),
    do: for(%{sender: "user"} = input <- Sessions.list_inputs(session.id), do: input)

  # What the server told `session` about its list.
  defp notices(session) do
    for %{sender: "server", idempotency_key: "needs-" <> _} = input <-
          Sessions.list_inputs(session.id),
        do: input.body
  end

  defp merge_pull(joseph, key), do: Sessions.send_input(joseph.id, said("Merge it", %{pull: key}))
  defp said(body, about), do: Map.merge(%{body: body, sender: "user"}, about)

  defp eventually(fun, attempts \\ 300) do
    cond do
      fun.() -> true
      attempts == 0 -> flunk("it never happened")
      true -> Process.sleep(10) && eventually(fun, attempts - 1)
    end
  end

  # The server's look at an agent, which its timer brings.
  defp look(session) do
    pid = GenServer.whereis(Server.via(session.id))
    send(pid, :check_agent)
    :sys.get_state(pid)
  end

  # Kills the session's process until its restarts are used up.
  defp use_up_restarts(session) do
    {crashes, _seconds} = CrashBudget.limit()

    for _ <- 1..crashes do
      eventually(fn -> GenServer.whereis(Server.via(session.id)) end)
      pid = GenServer.whereis(Server.via(session.id))
      :sys.get_state(pid)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    end

    eventually(fn -> Sessions.get_session(session.id).status == "failed" end)
  end

  describe "a pull request" do
    test "is approved at the commit the user was shown, and with none known not at all", %{
      joseph: joseph
    } do
      ended_with_pull(joseph)
      github({:open, "passed", nil})
      seq = ask(joseph, "May I merge #{@url}?")
      assert {:error, :no_commit} = Reactions.choose(joseph, seq, "✅")
      assert sent(joseph) == []

      github({:open, "passed", @head})
      assert {:ok, input} = Reactions.choose(joseph, seq, "✅")
      assert input.body =~ "#{@url} at commit #{@head}"
    end

    test "has one row and one answer, whoever asks about it", %{joseph: joseph} do
      ended_with_pull(joseph)
      github({:open, "passed", @head})
      [%{keys: [key]}] = Needs.list()
      seq = ask(joseph, "May I merge #{@url}?")

      # Joseph's question and the pull request are one matter.
      assert [%{kind: :question, keys: keys}] = Needs.list()
      assert key in keys

      :ok = Sessions.signal(joseph.id, "turn_started")
      assert {:ok, _} = Reactions.choose(joseph, seq, "✋")
      assert {:error, {:answered, "✋ Wait"}} = merge_pull(joseph, key)
      assert [_] = sent(joseph)
    end

    test "with another commit is another matter, and Joseph is told once", %{joseph: joseph} do
      ended_with_pull(joseph)
      github({:open, "passed", @head})
      seq = ask(joseph, "May I merge #{@url}?")
      key = "pull:#{@url}@#{@head}"

      github({:open, "passed", @next})
      assert {:error, :closed} = Reactions.choose(joseph, seq, "✅")
      assert {:error, :question_settled} = merge_pull(joseph, key)
      assert [%{kind: :pull_request, head: @next, answer: nil}] = Needs.list()

      for _ <- 1..2, do: Needs.check(DateTime.utc_now(), fn _, _ -> :ok end)
      assert [notice] = notices(joseph)
      assert notice =~ "May I merge"
    end

    test "that is merged with no commit ever known closes its question, and Joseph is told", %{
      joseph: joseph
    } do
      ended_with_pull(joseph)
      github({:open, "passed", nil})
      ask(joseph, "May I merge #{@url}?")
      github(:merged)
      assert Needs.list() == []
      Needs.check(DateTime.utc_now(), fn _, _ -> :ok end)
      assert [_] = notices(joseph)
    end
  end

  describe "a new conversation" do
    test "takes no reaction that was meant for the one before", %{joseph: joseph} do
      first = ask(joseph, "Keep the old limit?")
      {:ok, next} = Coordinator.restart()
      :ok = Sessions.signal(next.id, "ready")
      # A message of the new conversation with the same number.
      eventually(fn ->
        {:ok, event} =
          Tasks.notify_user(Sessions.get_session(next.id), "Delete it?", [], @options)

        event.seq >= first
      end)

      {:ok, input} = Reactions.choose(Sessions.get_session(joseph.id), first, "✅")
      assert input.session_id == next.id
      assert input.body =~ "Keep the old limit?"
      refute input.body =~ "Delete it?"
      assert Enum.any?(Needs.list(), &(&1.title == "Delete it?" and &1.answer == nil))
    end
  end

  describe "a task" do
    test "is given no answer that was meant for its earlier question", %{joseph: joseph} do
      task = task(joseph)
      first = asks(task, "Which limit?")
      {:ok, _} = Tasks.send_to_task(joseph, task.id, "32 MB", %{question: first})
      :ok = Sessions.signal(task.id, "turn_started")
      second = asks(task, "Delete the old names?")

      # From Joseph, from the user, and without saying what it answers.
      refused = {:error, :question_settled}
      assert Tasks.send_to_task(joseph, task.id, "Yes", %{question: first}) == refused
      assert Sessions.send_input(task.id, said("Yes", %{question: first})) == refused

      assert {:error, {:question_open, ^second, "Delete the old names?"}} =
               Tasks.send_to_task(joseph, task.id, "Yes")

      assert sent(task) == []
      assert {:ok, input} = Sessions.send_input(task.id, said("No", %{question: second}))
      assert input.body =~ "Delete the old names?"
    end

    test "in doubt about an answer does not have it taken for its next question", %{
      joseph: joseph
    } do
      task = task(joseph)
      first = asks(task, "Which limit?")
      Fake.unsure(true)
      Application.put_env(:joseph, :unconfirmed_grace, 0)
      on_exit(fn -> Application.delete_env(:joseph, :unconfirmed_grace) end)

      {:ok, %{state: "unconfirmed"}} =
        Tasks.send_to_task(joseph, task.id, "32 MB", %{question: first})

      look(task)
      assert [%{answer: %{state: "unclear", words: "32 MB", held: true}}] = Needs.list()

      # The task has gone on to another question.
      Fake.unsure(false)
      :ok = Sessions.signal(task.id, "turn_started")
      second = asks(task, "Delete the old names?")
      assert [%{seq: ^second, answer: %{state: "unclear", earlier: true}}] = Needs.list()
      assert Needs.count() == 1

      # The user says what becomes of it before anything else is sent.
      yes = said("Yes", %{question: second})
      assert Sessions.send_input(task.id, yes) == {:error, :unconfirmed}
      {_input, hold} = Sessions.unconfirmed_input(task.id)
      {:ok, _} = Sessions.resolve_input(task.id, hold, "drop")
      assert {:ok, _} = Sessions.send_input(task.id, yes)
      assert Needs.list() == []
    end
  end

  describe "an answer that is lost" do
    test "to a conversation with no restarts left gives the question back", %{joseph: joseph} do
      seq = ask(joseph, "Merge it?")
      :ok = Sessions.signal(joseph.id, "turn_started")
      {:ok, %{state: "queued"}} = Reactions.choose(joseph, seq, "✅")
      assert Needs.count() == 0

      use_up_restarts(joseph)
      assert [%{seq: ^seq, answer: answer}] = Needs.list()
      assert %{state: "unclear", words: "✅ Merge it", held: false} = answer
      assert Needs.count() == 1
    end

    test "with the turn it was typed in is the user's to send again", %{joseph: joseph} do
      Fake.mid_turn(true)
      seq = ask(joseph, "Merge it?")
      :ok = Sessions.signal(joseph.id, "turn_started")
      {:ok, %{state: "sent"}} = Reactions.choose(joseph, seq, "✅")
      assert Needs.count() == 0

      Fake.exited(true)
      Fake.terminal_since_is(:none)
      look(joseph)
      Fake.exited(false)

      # The agent is started again by what comes next, and is not given the
      # answer a second time.
      assert [%{seq: ^seq, answer: %{state: "unclear"}}] = Needs.list()
      {:ok, _} = Sessions.send_input(joseph.id, said("Are you there?", %{}))
      :ok = Sessions.signal(joseph.id, "turn_started")
      :ok = Sessions.signal(joseph.id, "turn_ended")
      id = joseph.id
      answer = hd(sent(joseph))
      assert answer.state == "undelivered"
      assert_received {:harness, :interject, ^id, given}
      assert given == answer.body
      refute_received {:harness, _operation, ^id, ^given}
    end

    test "because the user took it back is shown with what it said", %{joseph: joseph} do
      ended_with_pull(joseph)
      github({:open, "passed", @head})
      [%{keys: [key]}] = Needs.list()
      :ok = Sessions.signal(joseph.id, "turn_started")
      about = %{pull: key}
      {:ok, input} = Sessions.send_input(joseph.id, said("Merge it on Monday", about))
      {:ok, _} = Sessions.cancel_input(joseph.id, input.seq, %{sender: "user"})
      assert [%{answer: %{state: "unclear", words: "Merge it on Monday"}}] = Needs.list()

      # A push makes it another matter. The words are still there to be read,
      # and are no answer to it.
      github({:open, "passed", @next})
      assert [%{head: @next, keys: [next], answer: answer}] = Needs.list()
      assert %{state: "unclear", earlier: true, words: "Merge it on Monday"} = answer

      {:ok, _} = merge_pull(joseph, next)
      assert [%{answer: %{state: "answered", earlier: false}}] = Needs.list()
      github(:merged)
      assert Repo.all(Needs.Answer.live()) == []
    end

    test "after a push is shown with the new commit", %{joseph: joseph} do
      ended_with_pull(joseph)
      github({:open, "passed", @head})
      seq = ask(joseph, "May I merge #{@url}?")
      :ok = Sessions.signal(joseph.id, "turn_started")
      {:ok, input} = Reactions.choose(joseph, seq, "✅")
      github({:open, "passed", @next})
      {:ok, _} = Sessions.cancel_input(joseph.id, input.seq, %{sender: "user"})

      assert [%{kind: :pull_request, head: @next, answer: answer}] = Needs.list()
      assert %{state: "unclear", earlier: true, words: "✅ Merge it"} = answer
      assert Needs.count() == 1
      assert :ok = Needs.arrived(answer.id)
      assert [%{answer: nil}] = Needs.list()
    end
  end

  describe "a waiting task's question that Joseph asks" do
    setup %{joseph: joseph} do
      ended_with_pull(joseph)
      task = task(joseph)
      asks(task, "May I merge it?")
      %{task: task}
    end

    test "and that names a pull request is answered for its commit, once", %{
      joseph: joseph,
      task: task
    } do
      github({:open, "passed", @head})
      seq = ask(joseph, "limits asks: may it merge #{@url}?", [task.id])
      :ok = Sessions.signal(joseph.id, "turn_started")
      assert {:ok, input} = Reactions.choose(joseph, seq, "✅")
      assert input.body =~ "#{@url} at commit #{@head}"
      assert {:error, {:answered, "✅ Merge it"}} = merge_pull(joseph, "pull:#{@url}@#{@head}")
      assert [_] = sent(joseph)
    end

    test "waits for the commit, and is over when there is another", %{joseph: joseph, task: task} do
      github({:open, "passed", nil})
      seq = ask(joseph, "limits asks: may it merge #{@url}?", [task.id])
      assert {:error, :no_commit} = Reactions.choose(joseph, seq, "✅")

      github({:open, "passed", @head})
      github({:open, "passed", @next})
      assert {:error, :closed} = Reactions.choose(joseph, seq, "✅")
      # The task still waits, and has a row of its own again.
      assert [:pull_request, :task] = Needs.list() |> Enum.map(& &1.kind) |> Enum.sort()
    end
  end

  describe "a task that waits" do
    test "at its next question is not given the answer to the one before", %{joseph: joseph} do
      task = task(joseph)
      first = asks(task, "Which limit?")
      Fake.unsure(true)
      Application.put_env(:joseph, :unconfirmed_grace, 0)
      on_exit(fn -> Application.delete_env(:joseph, :unconfirmed_grace) end)
      {:ok, _} = Sessions.send_input(task.id, said("32 MB", %{question: first}))
      look(task)
      Fake.unsure(false)
      second = asks(task, "Delete the old names?")
      {_input, hold} = Sessions.unconfirmed_input(task.id)
      {:ok, _} = Sessions.resolve_input(task.id, hold, "send_again")

      assert [%{state: "queued"}] = sent(task)
      assert [%{seq: ^second, waits: true, answer: nil}] = Needs.list()

      # It goes once the task has the answer it waits for.
      {:ok, _} = Sessions.send_input(task.id, said("No", %{question: second}))
      assert [%{state: "queued"}, %{state: "delivered"}] = sent(task)
      :ok = Sessions.signal(task.id, "turn_started")
      :ok = Sessions.signal(task.id, "turn_ended")
      assert [%{state: "delivered", body: body}, _] = sent(task)
      assert body =~ "Which limit?"
    end

    test "cannot have had the answer it waits for", %{joseph: joseph} do
      task = task(joseph)
      seq = asks(task, "Which limit?")
      # The terminal shows a dialog, so the answer stays in the queue.
      Fake.hold_send(:dialog)
      {:ok, input} = Sessions.send_input(task.id, said("32 MB", %{question: seq}))
      assert input.state == "queued"
      {:ok, _} = Sessions.cancel_input(task.id, input.seq, %{sender: "user"})
      Fake.hold_send(nil)

      assert [%{answer: %{id: id, state: "unclear"}}] = Needs.list()
      assert Needs.arrived(id) == :error
      assert Needs.count() == 1
    end
  end

  test "a decision is not sent again when its pull request is merged before the agent goes", %{
    joseph: joseph
  } do
    Fake.mid_turn(true)
    ended_with_pull(joseph)
    github({:open, "passed", @head})
    :ok = Sessions.signal(joseph.id, "turn_started")
    {:ok, %{state: "sent"}} = merge_pull(joseph, "pull:#{@url}@#{@head}")
    github(:merged)

    Fake.exited(true)
    Fake.terminal_since_is(:none)
    look(joseph)
    Fake.exited(false)
    assert [%{state: "undelivered"}] = sent(joseph)
  end

  test "Joseph cannot replace a question while its answer is on the way", %{joseph: joseph} do
    seq = ask(joseph, "Keep the old limit?")
    :ok = Sessions.signal(joseph.id, "turn_started")
    {:ok, %{state: "queued"}} = Reactions.choose(joseph, seq, "✋")

    assert {:error, message} =
             Tasks.notify_user(joseph, "Which limit?", [], @options, nil, %{replaces: seq})

    assert message =~ "The user has answered this: ✋ Wait."
    assert {:error, _} = Tasks.notify_user(joseph, "Never mind.", [], nil, nil, %{replaces: seq})
    assert [%{seq: ^seq, answer: %{state: "answered"}}] = Needs.list()
  end

  # Each delivery asks what the input answers, in a session whose log can
  # hold hundreds of thousands of events.
  test "looking up an answer reads no log", %{joseph: joseph} do
    seq = ask(joseph, "Merge it?")
    {:ok, input} = Reactions.choose(joseph, seq, "✅")
    test = self()
    handler = "answers-#{joseph.id}"

    tell = fn _event, _times, query, _config ->
      if self() == test, do: send(test, {:asked, query.query, query.params})
    end

    :telemetry.attach(handler, [:joseph, :repo, :query], tell, nil)
    Repo.exists?(Needs.Answer.carried(joseph.id, input.seq))
    Repo.all(Needs.Answer.live("question:#{joseph.id}:#{seq}"))
    :telemetry.detach(handler)

    for _ <- 1..2 do
      assert_received {:asked, query, params}
      refute query =~ "events"
      %{rows: rows} = Repo.query!("EXPLAIN QUERY PLAN " <> query, params)
      plan = rows |> List.flatten() |> Enum.filter(&is_binary/1) |> Enum.join(" ")
      assert plan =~ "USING INDEX needs_answers"
      refute plan =~ "SCAN"
    end
  end
end
