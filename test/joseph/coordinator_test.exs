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
  end

  describe "a reply written in the terminal" do
    defp notes(session) do
      for %{type: "user_notified", payload: payload} <- Sessions.list_events(session.id),
          do: {payload["message"], payload["source"]}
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

  test "only Joseph can notify the user, and has no worker tools" do
    {:ok, coordinator} = Coordinator.ensure_started()

    assert {:ok, %{event: %{type: "user_notified", payload: %{"message" => "Done."}}}} =
             Tools.call(coordinator, "notify_user", %{"message" => "Done."})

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
