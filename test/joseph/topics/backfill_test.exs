defmodule Joseph.Topics.BackfillTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers, only: [running_session: 1, stop_sessions_on_exit: 0]

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.History.Masks
  alias Joseph.MCP.Tools
  alias Joseph.Sessions
  alias Joseph.Sessions.Event
  alias Joseph.Topics
  alias Joseph.Topics.Backfill

  setup do
    Fake.observe()
    stop_sessions_on_exit()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{joseph: Sessions.get_session(session.id)}
  end

  # A message written before topics were built: straight into the log,
  # with no topics.
  defp old_message(joseph, type, text, extra \\ %{}) do
    {sender, payload} =
      case type do
        :user -> {"user", %{body: text, text: text, input_seq: 0}}
        :joseph -> {"session/" <> joseph.id, Map.merge(%{message: text}, extra)}
      end

    {:ok, event} =
      Sessions.append_event(joseph.id, %{
        type: if(type == :user, do: "input_queued", else: "user_notified"),
        sender: sender,
        payload: payload
      })

    event.seq
  end

  defp backfills(joseph) do
    for %Event{type: "input_queued", sender: "server", payload: payload} <-
          Sessions.list_events(joseph.id),
        body = Jason.decode!(payload["body"]),
        body["type"] == "topic_backfill",
        do: body
  end

  defp names(joseph, seq),
    do: joseph.id |> Topics.of_messages([seq]) |> Map.get(seq, []) |> Enum.map(& &1.name)

  # Late enough that the conversation is quiet, past the grace period and
  # past the wait between batches.
  defp later(minutes \\ 180), do: DateTime.add(DateTime.utc_now(), minutes, :minute)

  defp end_turn(joseph, text \\ "Filed.") do
    :ok = Sessions.signal(joseph.id, "turn_ended", %{"last_assistant_message" => text})
  end

  describe "run/1" do
    test "sends Joseph the unsorted messages, masked, and files by a task's topics at once", %{
      joseph: joseph
    } do
      task = running_session(%{parent_id: joseph.id})
      Topics.tag_task(task.id, ["Fitness log"])

      question =
        old_message(joseph, :user, "My token is ghp_8KqN2vXyZ4mT7pLw9RcJ3fHs6DbGe1UoAi5Y")

      by_task = old_message(joseph, :joseph, "Logged the run.", %{tasks: [task.id]})
      answer = old_message(joseph, :joseph, "Noted.")
      Masks.sweep()

      # Two unsorted messages are too few until the conversation has been
      # quiet for half an hour.
      assert {:skip, :too_few} = Backfill.run(later(10))
      assert backfills(joseph) == []

      assert {:ok, %{filed: 1, asked: 2}} = Backfill.run(later())
      assert names(joseph, by_task) == ["Fitness log"]

      assert [batch] = backfills(joseph)
      assert %{"left" => 0, "topics" => ["Fitness log"]} = batch
      assert Enum.map(batch["messages"], & &1["seq"]) == [question, answer]

      assert [%{"from" => "user", "text" => text}, %{"from" => "joseph", "text" => "Noted."}] =
               batch["messages"]

      assert text == "My token is [redacted]"
      refute batch["message"] =~ "notify_user"
    end

    # Review of PR #172, finding 16.
    test "leaves out a topic name admitted under older rules", %{joseph: joseph} do
      Topics.tag_task(running_session(%{parent_id: joseph.id}).id, ["Fitness log"])

      Joseph.Repo.insert!(%Joseph.Topics.Topic{
        session_id: joseph.id,
        name: "Mail pwd: swordfish",
        key: "mail pwd: swordfish",
        colour: 2
      })

      old_message(joseph, :user, "One.")
      old_message(joseph, :joseph, "Two.")
      Masks.sweep()

      assert {:ok, %{asked: 2}} = Backfill.run(later())
      assert [batch] = backfills(joseph)
      refute inspect(batch) =~ "swordfish"
    end

    test "sends a message with no masked copy as not yet checked, never as written", %{
      joseph: joseph
    } do
      old_message(joseph, :user, "My token is ghp_8KqN2vXyZ4mT7pLw9RcJ3fHs6DbGe1UoAi5Y")

      assert {:ok, %{asked: 1}} = Backfill.run(later())
      assert [%{"messages" => [%{"text" => text}]}] = backfills(joseph)
      assert text == Masks.pending()
    end

    test "sends at once when ten are waiting, the newest fifty in one batch", %{joseph: joseph} do
      seqs = for n <- 1..60, do: old_message(joseph, :user, "Message number #{n}")
      {:ok, _} = Joseph.Tasks.notify_user(joseph, "Filed.", nil, nil, ["Calendar"])

      assert {:ok, %{asked: 50}} = Backfill.run(later(5))
      assert [%{"left" => 10, "messages" => messages}] = backfills(joseph)
      assert Enum.map(messages, & &1["seq"]) == Enum.take(seqs, -50)
    end

    test "leaves out what Joseph or the user filed, and new messages", %{
      joseph: joseph
    } do
      seq = old_message(joseph, :user, "Filed by the user")
      files = [%{seq: seq, topics: ["Fitness"], source: "user"}]
      {:ok, _} = Sessions.append_event(joseph.id, %{type: "topics_set", payload: %{files: files}})
      {:ok, _} = Joseph.Tasks.notify_user(joseph, "Filed.", nil, nil, ["Calendar"])
      assert {:skip, :nothing} = Backfill.run(later())

      # A message younger than the grace period is left for Joseph's answer.
      old_message(joseph, :user, "Just now")
      now = DateTime.add(DateTime.utc_now(), 3, :minute)
      Application.put_env(:joseph, :topic_backfill, check: nil, quiet: 0)
      on_exit(fn -> Application.put_env(:joseph, :topic_backfill, check: nil) end)
      Application.put_env(:joseph, :topic_grace, :timer.minutes(10))
      on_exit(fn -> Application.delete_env(:joseph, :topic_grace) end)
      assert {:skip, :nothing} = Backfill.run(now)
    end

    test "files a General default and Settle's filing again", %{joseph: joseph} do
      # Joseph's message with no topics and nothing to take them from.
      {:ok, said} = Joseph.Tasks.notify_user(joseph, "Hello.")
      assert said.payload["topics"] == ["General"]
      assert said.payload["topics_source"] == "default"

      user = old_message(joseph, :user, "Unanswered")
      Topics.settle(DateTime.add(DateTime.utc_now(), 3, :minute))
      assert names(joseph, user) == ["General"]

      assert {:ok, %{asked: 2}} = Backfill.run(later())
      assert [%{"messages" => messages}] = backfills(joseph)
      assert Enum.map(messages, & &1["seq"]) == [said.seq, user]
    end

    test "never interrupts a turn, and waits for a quiet conversation", %{joseph: joseph} do
      for n <- 1..12, do: old_message(joseph, :user, "Message number #{n}")

      {:ok, _} = Sessions.send_input(joseph.id, %{body: "A report", sender: "server"})
      assert Sessions.get_session(joseph.id).status == "running"
      assert {:skip, :busy} = Backfill.run(later())

      end_turn(joseph)
      assert {:skip, :not_quiet} = Backfill.run(DateTime.utc_now())
      assert {:ok, _} = Backfill.run(later())
    end

    test "sends one batch in fifteen minutes and never the same message twice", %{
      joseph: joseph
    } do
      for n <- 1..12, do: old_message(joseph, :user, "Message number #{n}")
      assert {:ok, %{asked: 12}} = Backfill.run(later(5))
      end_turn(joseph)

      for n <- 1..12, do: old_message(joseph, :user, "More number #{n}")
      Masks.sweep()
      assert {:skip, :too_soon} = Backfill.run(later(10))

      # Joseph filed none of the first batch; only the new ones go.
      assert {:ok, %{asked: 12}} = Backfill.run(later(60 * 4))
      assert [_, second] = backfills(joseph)
      assert Enum.all?(second["messages"], &String.starts_with?(&1["text"], "More"))
    end

    test "a turn that began with a batch passes nothing on to the user", %{joseph: joseph} do
      for n <- 1..12, do: old_message(joseph, :user, "Message number #{n}")
      assert {:ok, _} = Backfill.run(later())
      end_turn(joseph, "All filed.")

      refute Enum.any?(Sessions.list_events(joseph.id), &(&1.type == "user_notified"))
    end

    test "only the conversation in use", %{joseph: joseph} do
      for n <- 1..12, do: old_message(joseph, :user, "Message number #{n}")
      {:ok, _} = Sessions.cancel(joseph.id, %{reason: "new conversation"})
      assert {:skip, :no_conversation} = Backfill.run(later())
    end
  end

  describe "tag/2 and the tag_messages tool" do
    test "files messages, passes over filed ones and refuses others", %{joseph: joseph} do
      question = old_message(joseph, :user, "How is the gym plan?")
      answer = old_message(joseph, :joseph, "Going well.")
      {:ok, filed} = Joseph.Tasks.notify_user(joseph, "Filed.", nil, nil, ["Calendar"])

      assert {:ok, %{filed: [^question, ^answer], skipped: [skipped], refused: [%{seq: 999}]}} =
               Backfill.tag(joseph, [
                 %{"seq" => question, "topics" => ["Fitness"]},
                 %{"seq" => answer, "topics" => ["fitness", "Gym plan"]},
                 %{"seq" => filed.seq, "topics" => ["Other"]},
                 %{"seq" => 999, "topics" => ["Other"]}
               ])

      assert skipped == filed.seq
      assert names(joseph, question) == ["Fitness"]
      assert names(joseph, answer) == ["Fitness", "Gym plan"]
      assert names(joseph, filed.seq) == ["Calendar"]

      assert Enum.all?(
               Topics.of_messages(joseph.id, [question])[question],
               &(&1.source == "joseph")
             )
    end

    test "refuses more than fifty at once", %{joseph: joseph} do
      filings = for n <- 1..51, do: %{"seq" => n, "topics" => ["A"]}
      assert {:error, _} = Backfill.tag(joseph, filings)
    end

    test "is Joseph's tool", %{joseph: joseph} do
      seq = old_message(joseph, :user, "How is the gym plan?")

      assert {:ok, %{filed: [^seq]}} =
               Tools.call(joseph, "tag_messages", %{
                 "messages" => [%{"seq" => seq, "topics" => ["Fitness"]}]
               })
    end
  end
end
