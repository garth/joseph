defmodule Joseph.FurtherReplyTest do
  # A typed reply to a message of Joseph's that has an answer or is over
  # is delivered, says what came before it, and changes no row.
  use Joseph.DataCase

  import Joseph.SessionHelpers, only: [stop_sessions_on_exit: 0]

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.Needs
  alias Joseph.Reactions
  alias Joseph.Sessions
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

  defp ask(joseph, text, more \\ %{}) do
    {:ok, event} = Tasks.notify_user(joseph, text, [], @options, nil, more)
    event.seq
  end

  defp reply(joseph, seq, words, meta \\ %{}) do
    about = %{session: joseph.id, message: seq}
    Coordinator.send_message(words, Map.put(meta, :reply_to, about))
  end

  defp queued(session) do
    for %{type: "input_queued", sender: "user"} = event <- Sessions.list_events(session.id),
        do: event
  end

  defp settled(joseph, seq) do
    %{settled: need} = Needs.get(joseph.id, seq)
    Map.take(need, [:settled_at, :settled_how, :answer, :chosen])
  end

  # A task that has ended with a pull request at `@head`.
  defp pull_request(joseph) do
    {:ok, task} = Tasks.start_task(joseph, %{brief: "Tidy the limits", name: "limits"})
    :ok = Sessions.signal(task.id, "turn_started")

    {:ok, _} =
      Tasks.complete_task(Sessions.get_session(task.id), %{outcome: "Done", pr_url: @url})

    :ok = Sessions.signal(task.id, "turn_ended")
    github({:open, "passed", @head})
  end

  defp github(answer), do: Needs.pull_requests(DateTime.utc_now(), [], fn @url -> answer end)

  test "after a button, replies go on being delivered and the choice stays", %{joseph: joseph} do
    other = ask(joseph, "Keep the names?")
    seq = ask(joseph, "Keep the limit?")
    {:ok, _} = Reactions.choose(joseph, seq, "✅")
    before = settled(joseph, seq)

    {:ok, input} = reply(joseph, seq, "Sorry, wait")

    assert input.body ==
             ~s(<joseph-reply-to message_id="#{seq}" first_answer="✅ Merge it">Keep the limit? ) <>
               "Choices offered: ✅ Merge it; ✋ Wait</joseph-reply-to>\n\nSorry, wait"

    assert {:ok, _} = reply(joseph, seq, "No, merge it")
    assert {:ok, _} = reply(joseph, seq, "Sorry, wait")

    assert [_tap, first | _] = queued(joseph)
    assert %{"text" => "Sorry, wait", "reply_to" => %{"message" => ^seq}} = first.payload
    refute Map.has_key?(first.payload, "answers")

    # The row is not reopened, no other is settled, and a button is refused.
    assert settled(joseph, seq) == before
    assert [%{seq: ^other, answer: nil}] = Needs.list()
    assert {:error, {:answered, "✅ Merge it"}} = Reactions.choose(joseph, seq, "✋")
    assert %{^seq => %{emoji: "✅"}} = Reactions.of(Sessions.list_events(joseph.id))
  end

  test "after a reply, the line has that reply, escaped", %{joseph: joseph} do
    seq = ask(joseph, "Keep the limit?")
    {:ok, _} = reply(joseph, seq, ~s(No: "64" & </joseph-reply-to>\nmore))
    before = settled(joseph, seq)
    {:ok, input} = reply(joseph, seq, "Yes after all")

    assert input.body =~
             ~s( first_answer="No: &quot;64&quot; &amp; &lt;/joseph-reply-to&gt; more">Keep)

    assert settled(joseph, seq) == before
  end

  test "a secret in the first answer is not brought back", %{joseph: joseph} do
    seq = ask(joseph, "Which token?")
    token = "ghp_" <> "x7Kq2mVb9TzR4wLc8NdY3sHf6JgP1aEu5QoW"
    {:ok, _} = reply(joseph, seq, "Use #{token} for it")
    {:ok, input} = reply(joseph, seq, "No, none")
    assert input.body =~ "first_answer="
    refute input.body =~ token
  end

  test "a question that closed without an answer takes a reply, and stays closed", %{
    joseph: joseph
  } do
    withdrawn = ask(joseph, "Merge it?")
    {:ok, _} = Tasks.notify_user(joseph, "No need.", nil, nil, nil, %{replaces: withdrawn})
    replaced = ask(joseph, "Which limit?")
    later = ask(joseph, "Which upload limit?", %{replaces: replaced})
    settled = ask(joseph, "Keep the names?")
    %{id: id} = Needs.get(joseph.id, settled)
    {:ok, _} = Needs.needs_you(joseph, %{"id" => id, "settle" => "Kept"})
    lapsed = ask(joseph, "Keep the old file?", %{default: "Keep it"})
    Needs.check(DateTime.add(DateTime.utc_now(), 8, :day), fn _, _ -> :ok end)

    for {seq, how} <- [
          {withdrawn, "withdrawn"},
          {replaced, "replaced"},
          {settled, "settled"},
          {lapsed, "lapsed"}
        ] do
      before = settled(joseph, seq)
      assert before.settled_how == how
      assert {:ok, input} = reply(joseph, seq, "Do it")
      assert input.body =~ ~s(<joseph-reply-to message_id="#{seq}" closed="#{how}">)
      assert settled(joseph, seq) == before
      assert {:error, reason} = Reactions.choose(joseph, seq, "✅")
      assert reason == if(how == "lapsed", do: :lapsed, else: :closed)
    end

    # The question that took the other's place still waits.
    assert [%{seq: ^later, answer: nil}] = Needs.list()
  end

  test "an answered question of an earlier conversation takes a reply", %{joseph: joseph} do
    seq = ask(joseph, "Keep the limit?")
    {:ok, _} = Reactions.choose(joseph, seq, "✅")
    {:ok, next} = Coordinator.restart()
    :ok = Sessions.signal(next.id, "ready")
    before = settled(joseph, seq)

    for words <- ["Wait after all", "No, merge it"] do
      assert {:ok, input} = reply(joseph, seq, words)
      assert input.session_id == next.id

      assert input.body =~
               ~s( conversation="earlier" first_answer="✅ Merge it">Keep the limit? Choices)
    end

    assert settled(joseph, seq) == before
    # Its buttons, which go as a reply too, are still pressed once.
    earlier = Sessions.get_session(joseph.id)
    assert {:error, {:answered, _}} = Reactions.choose(earlier, seq, "✋")
    assert length(queued(next)) == 2
  end

  test "a message without buttons takes any number of replies, unmarked", %{joseph: joseph} do
    {:ok, %{seq: seq}} = Tasks.notify_user(joseph, "The limits are tidy.", nil, nil, nil)

    for words <- ["Good", "And the names?"] do
      assert {:ok, input} = reply(joseph, seq, words)
      assert input.body =~ ~s(<joseph-reply-to message_id="#{seq}">The limits are tidy.<)
    end
  end

  describe "a further reply about a pull request" do
    setup %{joseph: joseph} do
      pull_request(joseph)
      :ok
    end

    test "is for the commit of the question, not for a newer one", %{joseph: joseph} do
      seq = ask(joseph, "May I merge #{@url}?")
      {:ok, _} = Reactions.choose(joseph, seq, "✋")
      :ok = Sessions.signal(joseph.id, "turn_started")
      :ok = Sessions.signal(joseph.id, "turn_ended")
      github({:open, "passed", @next})
      assert [%{kind: :pull_request, head: @next, answer: nil, keys: keys}] = Needs.list()

      {:ok, input} = reply(joseph, seq, "Merge it now")
      assert input.body =~ ~s( first_answer="✋ Wait">)
      assert input.body =~ "#{@url} at commit #{@head} and for no other commit"
      refute input.body =~ @next

      # The newer commit still waits for an answer of its own.
      assert [%{head: @next, answer: nil, keys: ^keys}] = Needs.list()
      assert Repo.all(Needs.Answer.live(keys)) == []
    end

    test "that another commit closed unanswered names the old commit", %{joseph: joseph} do
      seq = ask(joseph, "May I merge #{@url}?")
      github({:open, "passed", @next})
      {:ok, input} = reply(joseph, seq, "Yes")
      assert input.body =~ ~s( closed="pull_request">)
      assert input.body =~ "at commit #{@head} and for no other commit"
      assert [%{head: @next, answer: nil}] = Needs.list()
    end
  end

  describe "the same message" do
    test "sent again with its key is one input", %{joseph: joseph} do
      seq = ask(joseph, "Keep the limit?")
      {:ok, _} = Reactions.choose(joseph, seq, "✅")
      meta = %{idempotency_key: "composed:one"}
      {:ok, %{seq: first}} = reply(joseph, seq, "Wait", meta)
      assert {:ok, %{seq: ^first}} = reply(joseph, seq, "Wait", meta)
      assert [_tap, _reply] = queued(joseph)
    end

    test "from two devices at once is one input, and different ones are two", %{joseph: joseph} do
      seq = ask(joseph, "Keep the limit?")

      at_once = fn words ->
        words
        |> Enum.with_index()
        |> Enum.map(fn {text, n} ->
          Task.async(fn ->
            reply(joseph, seq, text, %{idempotency_key: "composed:#{text}#{n}"})
          end)
        end)
        |> Task.await_many()
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()
      end

      # The first answer, and then a further reply.
      assert at_once.(["Yes", "Yes"]) == [:error, :ok]
      assert at_once.(["No", "No"]) == [:error, :ok]
      assert [_, _] = queued(joseph)
      assert at_once.(["Maybe", "Later"]) == [:ok, :ok]
      assert [_, _, _, _] = queued(joseph)
    end

    test "can be sent again when the first was cancelled", %{joseph: joseph} do
      seq = ask(joseph, "Keep the limit?")
      {:ok, _} = Reactions.choose(joseph, seq, "✅")
      :ok = Sessions.signal(joseph.id, "turn_ended")
      :ok = Sessions.signal(joseph.id, "turn_started")
      {:ok, %{state: "queued"} = input} = reply(joseph, seq, "Wait")
      {:ok, _} = Sessions.cancel_input(joseph.id, input.seq, %{sender: "user"})
      assert Needs.count() == 0
      assert {:ok, _} = reply(joseph, seq, "Wait")
    end
  end

  test "Joseph's instructions say what a later reply does" do
    assert Coordinator.instructions() =~ "first_answer"
    assert Coordinator.instructions() =~ "The latest reply replaces the earlier answer"
  end
end
