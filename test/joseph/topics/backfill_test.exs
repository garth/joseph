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

  describe "start/1" do
    test "sends Joseph the unfiled messages, masked, and files by a task's topics at once", %{
      joseph: joseph
    } do
      task = running_session(%{parent_id: joseph.id})
      Topics.tag_task(task.id, ["Fitness log"])

      question =
        old_message(joseph, :user, "My token is ghp_8KqN2vXyZ4mT7pLw9RcJ3fHs6DbGe1UoAi5Y")

      by_task = old_message(joseph, :joseph, "Logged the run.", %{tasks: [task.id]})
      answer = old_message(joseph, :joseph, "Noted.")
      Masks.sweep()

      assert {:ok, %{filed: 1, asked: 2}} = Backfill.start(joseph)
      assert names(joseph, by_task) == ["Fitness log"]

      assert [batch] = backfills(joseph)
      assert %{"batch" => 1, "of" => 1, "topics" => ["Fitness log"]} = batch
      assert Enum.map(batch["messages"], & &1["seq"]) == [question, answer]

      assert [%{"from" => "user", "text" => text}, %{"from" => "joseph", "text" => "Noted."}] =
               batch["messages"]

      assert text == "My token is [redacted]"

      # A repeat while the batch waits sends nothing new.
      assert {:ok, %{asked: 2}} = Backfill.start(joseph)
      assert [_] = backfills(joseph)
    end

    test "sends a message with no masked copy as not yet checked, never as written", %{
      joseph: joseph
    } do
      old_message(joseph, :user, "My token is ghp_8KqN2vXyZ4mT7pLw9RcJ3fHs6DbGe1UoAi5Y")

      assert {:ok, %{asked: 1}} = Backfill.start(joseph)
      assert [%{"messages" => [%{"text" => text}]}] = backfills(joseph)
      assert text == Masks.pending()
    end

    test "leaves out what Joseph or the user filed, and sends batches of fifty", %{
      joseph: joseph
    } do
      for n <- 1..60, do: old_message(joseph, :user, "Message number #{n}")
      {:ok, _} = Joseph.Tasks.notify_user(joseph, "Filed.", nil, nil, ["Calendar"])

      assert {:ok, %{asked: 60}} = Backfill.start(joseph)
      assert [%{"of" => 2} = first, second] = backfills(joseph)
      assert length(first["messages"]) == 50
      assert length(second["messages"]) == 10
    end

    test "with everything filed, sends nothing", %{joseph: joseph} do
      {:ok, _} = Joseph.Tasks.notify_user(joseph, "Filed.", nil, nil, ["Calendar"])
      assert {:ok, %{filed: 0, asked: 0}} = Backfill.start(joseph)
      assert backfills(joseph) == []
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
