defmodule Joseph.CoordinatorTest do
  use Joseph.DataCase

  alias Joseph.Coordinator
  alias Joseph.Harness
  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Policy
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Session}

  setup do
    Fake.observe()
    on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)
    :ok
  end

  test "ensure_started creates one session for Joseph and starts its agent" do
    assert {:ok, %Session{kind: "coordinator", status: "starting"} = session} =
             Coordinator.ensure_started()

    id = session.id
    # It starts with the server's opening message.
    assert_received {:harness, :start, ^id, opening}
    assert opening == Coordinator.opening()
    assert opening =~ "notify_user"
    assert session.harness == "claude-code"
    assert session.config_version

    assert {:ok, %Session{id: ^id}} = Coordinator.ensure_started()
    refute_received {:harness, :start, _, _}
  end

  test "a session of Joseph's that has failed is replaced" do
    {:ok, first} = Coordinator.ensure_started()
    {:ok, _} = Sessions.set_status(first.id, "failed")

    assert {:ok, %Session{} = second} = Coordinator.ensure_started()
    assert second.id != first.id
    assert Sessions.coordinator().id == second.id
  end

  test "a message from the user is delivered once the agent is ready" do
    {:ok, session} = Coordinator.ensure_started()

    {:ok, %Input{sender: "user", device: "phone"}} =
      Coordinator.send_message("hello", %{device: "phone"})

    assert [%Input{state: "queued"}] = Sessions.list_inputs(session.id)
    :ok = Sessions.signal(session.id, "ready")

    id = session.id
    assert_received {:harness, :send, ^id, "hello"}
  end

  test "its agent is told it is Joseph, with the guidance from AGENTS.md" do
    File.mkdir_p!(Joseph.Paths.get(:config))

    File.write!(
      Policy.path(),
      "---\ndelegation:\n  max_concurrent: 1\n---\nPrefer short briefs.\n"
    )

    {:ok, session} = Coordinator.ensure_started()
    context = Harness.context(session)

    assert context.role == :coordinator
    assert context.instructions =~ "You are Joseph, the one agent the user talks to"
    assert context.instructions =~ "Prefer short briefs."
  end

  test "its instructions say what a task can be launched with, and the defaults" do
    {:ok, session} = Coordinator.ensure_started()
    assert %Session{harness: "claude-code", model: nil, effort: nil} = session

    instructions = Harness.context(session).instructions

    assert instructions =~ "- claude-code. Models: fable, opus, sonnet, haiku"
    assert instructions =~ "Effort levels: low, medium, high, xhigh, max."

    assert instructions =~
             "The defaults are the claude-code harness, the harness's own choice of model " <>
               "and the harness's own choice of effort."

    assert instructions =~
             "You yourself were launched in the claude-code harness, with the harness's own " <>
               "choice of model and the harness's own choice of effort."

    # The starter template's guidance on the subject comes with it.
    assert instructions =~ "# Which harness, model and effort"
  end

  test "it is launched with the model and effort the policy gives it" do
    File.mkdir_p!(Joseph.Paths.get(:config))

    File.write!(Policy.path(), """
    ---
    delegation:
      default_model: sonnet
      default_effort: low
    coordinator:
      model: opus
      effort: high
    ---
    Use haiku for README edits.
    """)

    {:ok, session} = Coordinator.ensure_started()
    assert %Session{harness: "claude-code", model: "opus", effort: "high"} = session

    instructions = Harness.context(session).instructions

    assert instructions =~
             "The defaults are the claude-code harness, model sonnet and effort low."

    assert instructions =~ "with model opus and effort high."
    assert instructions =~ "Use haiku for README edits."
  end

  test "its instructions carry the rules that spare the plans' allowances" do
    instructions = Coordinator.instructions()

    assert instructions =~ "only for a direct follow-up"
    assert instructions =~ "You can see plan usage with get_usage"
    assert instructions =~ "ahead of an even pace"
    assert instructions =~ "at most two rounds"
    refute instructions =~ "cannot see plan usage"
  end

  test "its instructions say what workspace a task gets when it names none" do
    {:ok, session} = Coordinator.ensure_started()

    assert Harness.context(session).instructions =~
             "A task works in an empty scratch directory unless you give start_task a workspace."

    File.mkdir_p!(Joseph.Paths.get(:config))
    File.write!(Policy.path(), "---\nworkspaces:\n  default: none\n---\n")

    instructions = Coordinator.instructions(session)
    assert instructions =~ "A task has no workspace at all, not even a directory"
    refute instructions =~ "A task works in an empty scratch directory"
  end

  test "its instructions say to pass a model and effort the user or a rule names" do
    File.mkdir_p!(Joseph.Paths.get(:config))

    File.write!(Policy.path(), """
    ---
    delegation:
      default_model: sonnet
    ---
    Use haiku at low effort for documentation.
    Use opus at high effort for coding.
    """)

    {:ok, _} = Joseph.Preferences.put(:tasks, %{model: "fable", effort: nil})
    {:ok, session} = Coordinator.ensure_started()

    # The text is wrapped, so compare it with the line breaks taken out.
    instructions =
      Harness.context(session).instructions |> String.split() |> Enum.join(" ")

    # What the user asks for in a message.
    assert instructions =~ "start_task and create_schedule take harness, model and effort."
    assert instructions =~ "Give them when the user asks for them"

    # A rule in AGENTS.md, which comes with the instructions.
    assert instructions =~
             "or when your guidance from AGENTS.md has a rule for that kind of work"

    assert instructions =~ "Use haiku at low effort for documentation."
    assert instructions =~ "Use opus at high effort for coding."

    # Both come before the default, the one chosen in settings included.
    assert instructions =~ "What the user asks for in a message comes before a rule."

    assert instructions =~
             "What you give to start_task comes before every default, the ones the user " <>
               "set in the app's settings included."

    assert instructions =~ "The defaults are the claude-code harness, model fable"

    # Topics are broad areas of work, and sorting into them needs no one to ask.
    assert instructions =~ "It is clearly wider than a task and is reused across many tasks"
    assert instructions =~ "only when the user starts on a genuinely new area"
    assert instructions =~ "It needs no answer and the user is not told about it."
    refute instructions =~ "the user asked to sort"
  end

  describe "a reply written in the terminal" do
    defp notes(session) do
      for %{type: "user_notified", payload: payload} <- Sessions.list_events(session.id),
          do: {payload["message"], payload["source"]}
    end

    defp many_reports(session, n) do
      for i <- 1..n do
        {:ok, _} = Sessions.send_input(session.id, %{body: "Report #{i}", sender: "server"})
      end
    end

    defp turn(session, text, said) do
      {:ok, _} = Coordinator.send_message(text)
      said.()
      :ok = Sessions.signal(session.id, "turn_ended", %{"last_assistant_message" => "Hello!"})
    end

    setup do
      {:ok, session} = Coordinator.ensure_started()
      :ok = Sessions.signal(session.id, "ready")
      %{session: session}
    end

    test "is passed on to the user when Joseph did not use notify_user",
         %{session: session} do
      turn(session, "Hi", fn -> :ok end)
      assert notes(session) == [{"Hello!", "reply"}]
    end

    test "is left alone when Joseph spoke to the user in that turn", %{session: session} do
      turn(session, "Hi", fn ->
        {:ok, _} = Joseph.Tasks.notify_user(Sessions.get_session(session.id), "Hello from notify")
      end)

      assert notes(session) == [{"Hello from notify", nil}]

      # The next turn is judged on its own.
      turn(session, "And again", fn -> :ok end)
      assert notes(session) == [{"Hello from notify", nil}, {"Hello!", "reply"}]
    end

    test "is passed on when it answers a message that arrived during the turn",
         %{session: session} do
      Fake.mid_turn(true)

      turn(session, "Hi", fn ->
        {:ok, _} = Joseph.Tasks.notify_user(Sessions.get_session(session.id), "Hello from notify")
        # The second message is typed in while the first turn goes on.
        {:ok, %Input{state: "sent"}} = Coordinator.send_message("And one more thing")
      end)

      assert notes(session) == [{"Hello from notify", nil}, {"Hello!", "reply"}]
      assert Enum.all?(Sessions.list_inputs(session.id), &(&1.state == "delivered"))

      # The record of that message as delivered is not the start of a turn.
      :ok = Sessions.signal(session.id, "turn_started")
      :ok = Sessions.signal(session.id, "turn_ended", %{"last_assistant_message" => "Again"})
      assert length(notes(session)) == 2
    end

    test "is left alone when a report arrives after Joseph spoke, in the same turn",
         %{session: session} do
      Fake.mid_turn(true)
      {:ok, task} = Joseph.Tasks.start_task(Sessions.get_session(session.id), %{brief: "a"})

      turn(session, "Hi", fn ->
        {:ok, _} = Joseph.Tasks.notify_user(Sessions.get_session(session.id), "Hello from notify")
        # The task's report is typed in while the turn goes on.
        {:ok, _} = Joseph.Tasks.complete_task(task, %{outcome: "done"})
      end)

      assert notes(session) == [{"Hello from notify", nil}]
    end

    test "is passed on after more than 50 reports in a turn when Joseph did not speak",
         %{session: session} do
      Fake.mid_turn(true)

      turn(session, "Hi", fn -> many_reports(session, 60) end)

      assert notes(session) == [{"Hello!", "reply"}]
    end

    test "is left alone after more than 50 reports when Joseph spoke early in the turn",
         %{session: session} do
      Fake.mid_turn(true)

      turn(session, "Hi", fn ->
        {:ok, _} = Joseph.Tasks.notify_user(Sessions.get_session(session.id), "Hello from notify")
        many_reports(session, 60)
      end)

      assert notes(session) == [{"Hello from notify", nil}]
    end

    test "is left alone when the server nudges Joseph after it spoke, in the same turn",
         %{session: session} do
      Fake.mid_turn(true)

      turn(session, "Hi", fn ->
        {:ok, _} = Joseph.Tasks.notify_user(Sessions.get_session(session.id), "Hello from notify")
        {:ok, _} = Sessions.send_input(session.id, %{body: "Nudge", sender: "server"})
      end)

      assert notes(session) == [{"Hello from notify", nil}]
    end

    test "is left alone in a turn a report began when Joseph spoke, and judged afresh next turn",
         %{session: session} do
      {:ok, task} = Joseph.Tasks.start_task(Sessions.get_session(session.id), %{brief: "a"})
      {:ok, _} = Joseph.Tasks.complete_task(task, %{outcome: "done"})
      {:ok, _} = Joseph.Tasks.notify_user(Sessions.get_session(session.id), "It is done")
      :ok = Sessions.signal(session.id, "turn_ended", %{"last_assistant_message" => "Summary"})
      assert notes(session) == [{"It is done", nil}]

      turn(session, "And again", fn -> :ok end)
      assert notes(session) == [{"It is done", nil}, {"Hello!", "reply"}]
    end

    test "its answer to the server's opening message is not passed on" do
      {:ok, session} = Coordinator.restart()
      :ok = Sessions.signal(session.id, "ready")
      :ok = Sessions.signal(session.id, "turn_started")
      :ok = Sessions.signal(session.id, "turn_ended", %{"last_assistant_message" => "ready"})

      assert notes(session) == []
    end

    test "is not passed on when there is nothing in it", %{session: session} do
      {:ok, _} = Coordinator.send_message("Hi")
      :ok = Sessions.signal(session.id, "turn_ended", %{"last_assistant_message" => "  "})
      :ok = Sessions.signal(session.id, "turn_ended", nil)
      assert notes(session) == []
    end

    test "is not passed on once the conversation has ended", %{session: session} do
      {:ok, _} = Coordinator.send_message("Hi")
      {:ok, _next} = Coordinator.restart()
      assert Sessions.get_session(session.id).status == "cancelled"

      # The old agent's last turn ends after the reset, with its token.
      _ = Sessions.signal(session.id, "turn_ended", %{"last_assistant_message" => "Hello!"})
      assert notes(session) == []
    end

    test "a worker's reply is not passed on", %{session: session} do
      {:ok, task} = Joseph.Tasks.start_task(session, %{brief: "a"})
      :ok = Sessions.signal(task.id, "turn_ended", %{"last_assistant_message" => "Done."})
      assert notes(task) == []
    end

    test "is passed on only from the conversation in use", %{session: session} do
      {:ok, _} = Coordinator.send_message("Hi")

      # A second open conversation, as two starts at once could once make.
      {:ok, other} =
        Repo.insert(%Session{
          kind: "coordinator",
          name: "coordinator",
          origin: "server",
          harness: "claude-code",
          status: "idle",
          native_session_id: "native-other"
        })

      {:ok, _} = Sessions.send_input(other.id, %{body: "Hi", sender: "user"})
      assert Sessions.coordinator().id == session.id

      :ok = Sessions.signal(other.id, "turn_started")
      :ok = Sessions.signal(other.id, "turn_ended", %{"last_assistant_message" => "Hello!"})
      assert notes(other) == []

      # The same from the conversation in use is passed on.
      :ok = Sessions.signal(session.id, "turn_ended", %{"last_assistant_message" => "Hello!"})
      assert notes(session) == [{"Hello!", "reply"}]
    end
  end

  describe "a conversation that has ended" do
    setup do
      {:ok, session} = Coordinator.ensure_started()
      :ok = Sessions.signal(session.id, "ready")
      {:ok, _} = Coordinator.send_message("Hi")
      {:ok, _next} = Coordinator.restart()
      %{session: Sessions.get_session(session.id)}
    end

    test "records nothing its agent's signals carry", %{session: session} do
      assert session.status == "cancelled"
      events = Sessions.list_events(session.id)
      id = session.id
      assert_received {:harness, :stop, ^id, nil}

      # The old agent goes on with the old token: a notification, a turn,
      # an ID of its own, a model and effort, and a reply.
      _ = Sessions.signal(id, "notification", %{"message" => "Anything", "waiting" => "prompt"})

      _ =
        Sessions.signal(id, "turn_started", %{"native_session_id" => "other", "model" => "haiku"})

      :ok =
        Sessions.signal(id, "turn_ended", %{
          "native_session_id" => "other",
          "model" => "haiku",
          "effort" => "max",
          "last_assistant_message" => "Hello!"
        })

      assert Sessions.list_events(id) == events
      assert Sessions.get_session(id) == session

      # Its turn is over, so its agent is stopped again, in case it was not.
      assert_received {:harness, :stop, ^id, nil}
      assert {:error, {:unknown_signal, "nonsense"}} = Sessions.signal(id, "nonsense")
    end

    test "says nothing more to the user, though a call let in before the reset is still on",
         %{session: session} do
      events = Sessions.list_events(session.id)

      # notify_user and react_to_user, past the check that the caller is
      # the conversation in use, as a reset comes.
      assert {:error, :conversation_ended} = Joseph.Tasks.notify_user(session, "Late", [])
      assert {:error, :conversation_ended} = Joseph.Reactions.react_to_user(session, "👍")

      assert Sessions.list_events(session.id) == events

      assert {:error, "this conversation has ended" <> _} =
               Tools.call(session, "notify_user", %{"message" => "Late"})
    end

    test "takes no event into its log but the clean-up after an archive", %{session: session} do
      events = Sessions.list_events(session.id)

      # What a call let in before the reset, or the bridge of its old
      # agent, could still write.
      for type <- ~w(bridge_reconnected memory_changed policy_decision progress) do
        assert {:error, :conversation_ended} =
                 Sessions.append_event(session.id, %{type: type, sender: "server", payload: %{}}),
               type
      end

      assert Sessions.list_events(session.id) == events

      assert {:ok, %{type: "files_removed"}} =
               Sessions.append_event(session.id, %{type: "files_removed", sender: "server"})
    end
  end

  test "two starts at once make one conversation" do
    {:ok, first} = Coordinator.ensure_started()

    # A caller that found none in use before the first was created.
    attrs = %{kind: "coordinator", name: "coordinator", harness: "claude-code", origin: "server"}
    assert {:error, {:coordinator_in_use, %Session{id: id}}} = Sessions.create_session(attrs)
    assert id == first.id

    {:ok, _} = Sessions.set_status(first.id, "failed")

    started =
      1..4
      |> Enum.map(fn _ -> Task.async(&Coordinator.ensure_started/0) end)
      |> Enum.map(&Task.await/1)

    assert [{:ok, %Session{id: second}}] = Enum.uniq_by(started, fn {:ok, s} -> s.id end)
    assert second != first.id
    assert Sessions.coordinator().id == second

    assert Repo.aggregate(
             from(s in Session, where: s.kind == "coordinator" and s.status != "failed"),
             :count
           ) == 1
  end

  test "restart ends the conversation and starts another" do
    {:ok, first} = Coordinator.ensure_started()
    {:ok, task} = Joseph.Tasks.start_task(first, %{brief: "a"})

    assert {:ok, %Session{} = second} = Coordinator.restart()
    assert second.id != first.id
    assert Sessions.get_session(first.id).status == "cancelled"
    assert Sessions.coordinator().id == second.id

    # A task of the old conversation reports to the new one.
    {:ok, _} = Joseph.Tasks.complete_task(task, %{outcome: "done"})
    assert [%Input{body: body}] = Sessions.list_inputs(second.id)
    assert body =~ "task_completed"
  end

  # A second open conversation, as two starts at once could leave before
  # the server refused one, numbered as the migration numbered it.
  defp leftover_conversation do
    Repo.insert!(%Session{
      kind: "coordinator",
      name: "coordinator",
      origin: "server",
      harness: "claude-code",
      status: "idle",
      conversation: Repo.one(from s in Session, select: max(s.conversation)) + 1,
      native_session_id: "native-leftover"
    })
  end

  test "restart ends every open conversation, one left from an older release too" do
    {:ok, first} = Coordinator.ensure_started()
    leftover = leftover_conversation()

    assert {:ok, %Session{} = next} = Coordinator.restart()
    refute next.id in [first.id, leftover.id]
    assert Sessions.get_session(first.id).status == "cancelled"
    assert Sessions.get_session(leftover.id).status == "cancelled"
    assert Sessions.coordinator().id == next.id
  end

  test "ensure_started ends the open conversations older than the one in use" do
    {:ok, first} = Coordinator.ensure_started()
    newer = leftover_conversation()

    # The newest conversation is the one in use.
    assert {:ok, %Session{id: id}} = Coordinator.ensure_started()
    assert id == newer.id
    assert Sessions.get_session(first.id).status == "cancelled"
    assert Sessions.coordinator().id == newer.id
  end

  # Holds the crash budget's mark that it is giving the session up, so the
  # session cannot be started to be cancelled.
  defp give_up(session) do
    :ok = GenServer.stop(Sessions.Server.via(session.id), :shutdown)
    holder = spawn(fn -> receive do: (:done -> :ok) end)
    :ets.insert(Joseph.Sessions.CrashBudget, {{:giving_up, session.id}, holder})

    on_exit(fn ->
      send(holder, :done)
      :ets.delete(Joseph.Sessions.CrashBudget, {:giving_up, session.id})
    end)
  end

  test "a conversation that could not be ended never becomes the one in use" do
    {:ok, first} = Coordinator.ensure_started()
    newer = leftover_conversation()
    give_up(first)

    # The older one cannot be ended. The newer one is in use all the same.
    assert {:ok, %Session{id: id}} = Coordinator.ensure_started()
    assert id == newer.id
    assert Sessions.get_session(first.id).status == "starting"
    assert {:error, _} = Tools.call(first, "notify_user", %{"message" => "Still here."})

    # When the newer one ends, the leftover is the only one open, and it
    # is still not in use: its token gets no tools, and no conversation
    # is created beside it.
    {:ok, _} = Sessions.set_status(newer.id, "failed")
    assert Sessions.coordinator() == nil
    assert {:error, message} = Tools.call(first, "notify_user", %{"message" => "Still here."})
    assert message =~ "ended"

    first_id = first.id
    assert {:error, {:conversations_open, [^first_id]}} = Coordinator.ensure_started()
    assert Repo.aggregate(from(s in Session, where: s.kind == "coordinator"), :count) == 2
  end

  test "a reset ends a leftover before the conversation in use, and stops when it cannot" do
    {:ok, first} = Coordinator.ensure_started()
    newer = leftover_conversation()
    give_up(first)

    assert {:error, :crash_loop} = Coordinator.restart()
    assert Sessions.get_session(newer.id).status == "idle"
    assert Sessions.coordinator().id == newer.id
  end

  test "restart says so when it cannot end the conversation, and starts none" do
    {:ok, first} = Coordinator.ensure_started()
    give_up(first)

    assert {:error, :crash_loop} = Coordinator.restart()
    assert Sessions.coordinator().id == first.id
    assert Repo.aggregate(from(s in Session, where: s.kind == "coordinator"), :count) == 1
  end

  test "a reset whose old agent cannot be stopped starts no conversation" do
    {:ok, first} = Coordinator.ensure_started()
    Fake.fail([:stop])

    assert {:error, {:harness_not_stopped, :fake_failure}} = Coordinator.restart()
    assert Sessions.coordinator().id == first.id
    assert Repo.aggregate(from(s in Session, where: s.kind == "coordinator"), :count) == 1

    Fake.fail([])
    assert {:ok, %Session{} = next} = Coordinator.restart()
    assert next.id != first.id
    assert Sessions.get_session(first.id).status == "cancelled"
  end

  test "only Joseph can notify the user, and has no worker tools" do
    {:ok, coordinator} = Coordinator.ensure_started()

    assert {:ok, %{seq: seq}} = Tools.call(coordinator, "notify_user", %{"message" => "Done."})

    assert %{type: "user_notified", payload: %{"message" => "Done."}} =
             Enum.find(Sessions.list_events(coordinator.id), &(&1.seq == seq))

    names = coordinator |> Tools.list() |> Enum.map(& &1.name)
    assert "notify_user" in names
    assert "start_task" in names
    refute "complete_task" in names

    {:ok, %{task: %{id: task_id}}} = Tools.call(coordinator, "start_task", %{"brief" => "a"})
    task = Sessions.get_session(task_id)

    assert :unknown_tool = Tools.call(task, "notify_user", %{"message" => "hi"})
    refute "notify_user" in (task |> Tools.list() |> Enum.map(& &1.name))
  end
end
