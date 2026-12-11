defmodule Joseph.HistoryTest do
  use Joseph.DataCase

  alias Joseph.Coordinator
  alias Joseph.Harness
  alias Joseph.Harness.Fake
  alias Joseph.History
  alias Joseph.Reactions
  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    Fake.observe()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    {:ok, session} = Coordinator.ensure_started()
    :ok = Sessions.signal(session.id, "ready")
    %{session: session}
  end

  defp joseph(session), do: Sessions.get_session(session.id)

  defp say(session, text) do
    {:ok, event} = Tasks.notify_user(joseph(session), text, [], nil)
    event
  end

  # A message from the user, delivered to the agent at once.
  defp tell(text) do
    {:ok, _input} = Coordinator.send_message(text)
    session = Sessions.coordinator()
    :ok = Sessions.signal(session.id, "turn_ended")
    session
  end

  defp reset do
    {:ok, session} = Coordinator.restart()
    :ok = Sessions.signal(session.id, "ready")
    session
  end

  describe "a reset" do
    test "closes the conversation, keeps it whole and starts the next number", %{
      session: first
    } do
      tell("Is the backup done?")
      say(first, "Yes, it finished at 04:10.")

      second = reset()
      assert second.id != first.id

      assert {[current, earlier], 2} = History.list()

      assert %{number: 2, ended: "current", ended_at: nil, messages: 0, title: nil} = current
      assert current.id == second.id

      assert %{number: 1, ended: "reset", messages: 2, title: "Is the backup done?"} = earlier
      assert earlier.id == first.id
      assert %DateTime{} = earlier.ended_at
      assert DateTime.compare(earlier.started_at, earlier.ended_at) != :gt

      # Nothing of the first was removed.
      assert [%{from: "user", text: "Is the backup done?"}, %{from: "joseph"}] =
               first.id |> Sessions.list_events() |> History.entries()

      assert History.number(second) == 2
      assert History.previous(second).number == 1
      assert History.previous(first) == nil
      assert History.for_session(first.id).number == 1
      assert History.count() == 2
    end

    test "after a failure, the next conversation follows it", %{session: first} do
      tell("Hello")
      {:ok, _} = Sessions.set_status(first.id, "failed")
      {:ok, second} = Coordinator.ensure_started()

      assert History.get(1).ended == "failed"
      assert %{ended: "current", id: id} = History.get(2)
      assert id == second.id
      assert History.get(3) == nil
      assert History.get("1") == nil
    end

    test "pages the list, newest first" do
      for _ <- 1..3, do: reset()

      assert {[%{number: 4}, %{number: 3}], 4} = History.list(limit: 2)
      assert {[%{number: 2}, %{number: 1}], 4} = History.list(limit: 2, offset: 2)
    end
  end

  describe "entries" do
    test "carry reactions on the message they answer, and count no reaction as a message",
         %{session: session} do
      tell("Archive the finished tasks")
      {:ok, _} = Reactions.react_to_user(joseph(session), "👍")

      {:ok, asked} =
        Tasks.notify_user(joseph(session), "Merge it?", [], [
          %{"emoji" => "👍", "label" => "Yes"},
          "👎"
        ])

      {:ok, _} = Reactions.choose(joseph(session), asked.seq, "👍", %{})

      assert [user, question] = session.id |> Sessions.list_events() |> History.entries()
      assert user.reaction.emoji == "👍"
      assert question.reaction == %{emoji: "👍", label: "Yes"}
      assert [%{emoji: "👍", label: "Yes"}, %{emoji: "👎"}] = question.options

      assert History.get(1).messages == 2
    end

    test "leave out reports unless asked, and mark compactions", %{session: session} do
      tell("Start the backup")

      {:ok, _} =
        Sessions.send_input(session.id, %{
          body: ~s({"type":"task_completed","outcome":"done"}),
          sender: "session/abc"
        })

      {:ok, _} = Sessions.append_event(session.id, %{type: "compacted", payload: %{}})
      say(session, "The backup is done.")

      events = Sessions.list_events(session.id)

      assert ["message", "compacted", "message"] = Enum.map(History.entries(events), & &1.kind)

      assert ["message", "report", "compacted", "message"] =
               events |> History.entries(reports: true) |> Enum.map(& &1.kind)

      assert %{compactions: 1, messages: 2} = History.get(1)
    end
  end

  describe "read/2" do
    test "gives the latest entries, oldest first, and pages back and on", %{session: session} do
      for n <- 1..30, do: say(session, "Message #{n}")

      {:ok, page} = History.read(1)
      assert length(page.entries) == 20
      assert hd(page.entries).text == "Message 11"
      assert List.last(page.entries).text == "Message 30"
      assert page.total == 30
      assert page.earlier
      refute page.later

      {:ok, older} = History.read(1, before: page.first)
      assert Enum.map(older.entries, & &1.text) == Enum.map(1..10, &"Message #{&1}")
      refute older.earlier
      assert older.later

      {:ok, on} = History.read(1, after: older.last, limit: 5)
      assert Enum.map(on.entries, & &1.text) == Enum.map(11..15, &"Message #{&1}")
      assert on.earlier and on.later

      {:ok, few} = History.read(1, limit: 500)
      assert length(few.entries) == 30

      assert {:error, :not_found} = History.read(9)
    end

    test "cuts long entries and keeps a page within the budget", %{session: session} do
      long = String.duplicate("word ", 1_000)
      for _ <- 1..10, do: say(session, long)

      {:ok, page} = History.read(1)
      assert [entry | _] = page.entries
      assert entry.truncated
      assert entry.chars == String.length(long)
      assert String.length(entry.text) < 1_100

      {:ok, wide} = History.read(1, max_chars: 8_000)
      assert Enum.sum_by(wide.entries, &String.length(&1.text)) <= History.limits().budget
      assert length(wide.entries) < 10
      assert wide.earlier
    end

    test "takes out obvious secrets", %{session: session} do
      say(session, "Use GH_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123 for that.")

      {:ok, %{entries: [entry]}} = History.read(1)
      refute entry.text =~ "ghp_"
      assert entry.text =~ "[redacted]"
    end
  end

  describe "search/2" do
    test "finds messages that hold every word, in any conversation, newest first", %{
      session: first
    } do
      tell("Please check the BACKUP of the photos")
      say(first, "The photo backup is fine.")
      second = reset()
      say(second, "Nothing about that here.")
      tell("Is the backup of the photos still fine?")

      assert {[newest, older, oldest], false} = History.search("photo backup")
      assert {newest.conversation, newest.from} == {2, "user"}
      assert {older.conversation, older.from} == {1, "joseph"}
      assert {oldest.conversation, oldest.from} == {1, "user"}

      assert {[_one], true} = History.search("backup", limit: 1)

      assert {[%{conversation: 1}, %{conversation: 1}], false} =
               History.search("backup", conversation: 1)

      assert {[], false} = History.search("   ")
      assert {[], false} = History.search("backup zebra")
    end

    test "takes % and _ as plain characters", %{session: session} do
      say(session, "It is 50% done.")
      say(session, "It is 50 done.")

      assert {[%{text: "It is 50% done."}], false} = History.search("50%")
      assert {[], false} = History.search("5_")
    end

    test "snippet/3 marks the words round the first one found" do
      text = String.duplicate("a ", 200) <> "the Backup ran " <> String.duplicate("b ", 200)
      parts = History.snippet(text, ["backup"], 60)

      assert {"Backup", true} in parts
      assert hd(parts) |> elem(0) |> String.starts_with?("…")
      assert List.last(parts) |> elem(0) |> String.ends_with?("…")
    end
  end

  describe "Joseph's instructions" do
    test "say the history exists, and after a reset name the conversation before it", %{
      session: first
    } do
      instructions = Harness.context(first).instructions
      assert instructions =~ "list_conversations"
      refute instructions =~ "This is conversation"

      tell("Remind me about the dentist on Friday")
      say(first, "Made a schedule for Friday at 09:00.")
      second = reset()

      instructions = Harness.context(second).instructions
      assert instructions =~ "This is conversation 2."
      assert instructions =~ "conversation 1, began at"
      assert instructions =~ "ended when the user reset it"
      assert instructions =~ "It holds 2 messages."
      assert instructions =~ "user (seq"
      assert instructions =~ "Remind me about the dentist on Friday"
      assert instructions =~ "you (seq"
      assert instructions =~ "Made a schedule for Friday at 09:00."
    end

    test "carry only the last few messages of the one before, cut short", %{session: first} do
      for n <- 1..10, do: say(first, "Note #{n} " <> String.duplicate("x", 1_000))
      second = reset()

      instructions = Coordinator.history(second)
      refute instructions =~ "Note 4 "
      assert instructions =~ "Note 5 "
      assert instructions =~ "Note 10 "
      assert instructions =~ "characters left out"
    end
  end
end
