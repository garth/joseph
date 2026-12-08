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

  test "ensure_started creates one coordinator and starts its agent" do
    assert {:ok, %Session{kind: "coordinator", status: "starting"} = session} =
             Coordinator.ensure_started()

    id = session.id
    assert_received {:harness, :start, ^id, nil}
    assert session.harness == "claude-code"
    assert session.config_version

    assert {:ok, %Session{id: ^id}} = Coordinator.ensure_started()
    refute_received {:harness, :start, _, _}
  end

  test "a coordinator that has failed is replaced" do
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

  test "its agent is a coordinator, with the guidance from AGENTS.md" do
    File.mkdir_p!(Joseph.Paths.get(:config))

    File.write!(
      Policy.path(),
      "---\ndelegation:\n  max_concurrent: 1\n---\nPrefer short briefs.\n"
    )

    {:ok, session} = Coordinator.ensure_started()
    context = Harness.context(session)

    assert context.role == :coordinator
    assert context.instructions =~ "You are the coordinator in Joseph"
    assert context.instructions =~ "Prefer short briefs."
  end

  test "only the coordinator can notify the user, and has no worker tools" do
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
