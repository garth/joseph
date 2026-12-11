defmodule Joseph.CompactTest do
  @moduledoc """
  Compacting Joseph's conversation on request: the harness is asked once
  the agent is free, nothing else is typed in while it works, and the log
  says how it ended.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.Sessions
  alias Joseph.Sessions.{Server, Session}

  setup do
    stop_sessions_on_exit()
    Fake.observe()

    coordinator =
      running_session(%{kind: "coordinator", name: "coordinator", harness: "claude-code"})

    %{coordinator: coordinator}
  end

  defp idle(session) do
    :ok = Sessions.signal(session.id, "turn_ended")
    session
  end

  defp types(session) do
    for event <- Sessions.list_events(session.id),
        String.starts_with?(event.type, "compact"),
        do: event.type
  end

  defp payload(session, type) do
    session.id
    |> Sessions.list_events()
    |> Enum.filter(&(&1.type == type))
    |> List.last()
    |> Map.fetch!(:payload)
  end

  # Runs the server's regular check of the agent at once.
  defp check(session) do
    [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, session.id)
    Kernel.send(pid, :check_agent)
    # A call waits for the check to be handled.
    Sessions.pending_permissions(session.id)
  end

  test "an idle Joseph compacts at once and is free again when the harness says it is done",
       %{coordinator: coordinator} do
    idle(coordinator)

    assert {:ok, :running} = Coordinator.compact(%{device: nil})
    assert_receive {:harness, :compact, _, instructions}
    assert instructions == Coordinator.compact_instructions()

    assert %Session{status: "running"} = Sessions.get_session(coordinator.id)
    assert types(coordinator) == ["compact_requested", "compact_started"]
    assert {:running, _, _} = Sessions.compact_state(coordinator.id)

    :ok = Sessions.signal(coordinator.id, "compacted", %{"trigger" => "manual"})

    assert %Session{status: "idle"} = Sessions.get_session(coordinator.id)
    assert types(coordinator) == ["compact_requested", "compact_started", "compacted"]
    assert payload(coordinator, "compacted")["trigger"] == "manual"
    assert Sessions.compact_state(coordinator.id) == nil
  end

  test "a busy Joseph compacts when its turn ends, before its next message",
       %{coordinator: coordinator} do
    assert {:ok, :queued} = Coordinator.compact()
    refute_receive {:harness, :compact, _, _}, 50
    assert {:queued, _} = Sessions.compact_state(coordinator.id)

    {:ok, _} = Coordinator.send_message("What is left to do?")
    refute_receive {:harness, :send, _, _}, 50

    idle(coordinator)
    assert_receive {:harness, :compact, _, _}
    refute_receive {:harness, :send, _, _}, 50
    assert %Session{status: "running"} = Sessions.get_session(coordinator.id)

    :ok = Sessions.signal(coordinator.id, "compacted", %{"trigger" => "manual"})
    assert_receive {:harness, :send, _, "What is left to do?"}
  end

  test "asking again while one waits does not ask twice", %{coordinator: coordinator} do
    assert {:ok, :queued} = Coordinator.compact()
    assert {:ok, :queued} = Coordinator.compact()
    assert types(coordinator) == ["compact_requested"]

    idle(coordinator)
    assert_receive {:harness, :compact, _, _}
    assert {:ok, :running} = Coordinator.compact()
    refute_receive {:harness, :compact, _, _}, 50
  end

  test "nothing is typed in while the agent compacts", %{coordinator: coordinator} do
    Fake.mid_turn(true)
    idle(coordinator)
    {:ok, :running} = Coordinator.compact()

    {:ok, _} = Coordinator.send_message("Are you there?")
    check(coordinator)
    refute_receive {:harness, :interject, _, _}, 50
    refute_receive {:harness, :send, _, _}, 50
  end

  test "a compaction the harness turns down is written down and frees Joseph",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :running} = Coordinator.compact()
    {:ok, _} = Coordinator.send_message("Next question")

    Fake.refuses_compact("Not enough messages to compact.")
    check(coordinator)

    assert types(coordinator) == ["compact_requested", "compact_started", "compact_failed"]
    failure = payload(coordinator, "compact_failed")
    assert failure["reason"] == "refused"
    assert failure["message"] == "Not enough messages to compact."

    # The message that waited goes in, which starts a turn.
    assert_receive {:harness, :send, _, "Next question"}
  end

  test "a compaction that takes too long is given up on", %{coordinator: coordinator} do
    Application.put_env(:joseph, :compact_timeout, 0)
    on_exit(fn -> Application.delete_env(:joseph, :compact_timeout) end)

    idle(coordinator)
    {:ok, :running} = Coordinator.compact()
    check(coordinator)

    assert payload(coordinator, "compact_failed")["reason"] == "timeout"
    assert %Session{status: "idle"} = Sessions.get_session(coordinator.id)
  end

  test "a harness that cannot type the command leaves Joseph as it was",
       %{coordinator: coordinator} do
    idle(coordinator)
    Fake.fail([:compact])

    assert {:ok, :queued} = Coordinator.compact()
    assert payload(coordinator, "compact_failed")["reason"] == "harness_error"
    assert %Session{status: "idle"} = Sessions.get_session(coordinator.id)
    refute "compact_started" in types(coordinator)
  end

  test "a compaction the harness makes of its own accord is written down",
       %{coordinator: coordinator} do
    :ok = Sessions.signal(coordinator.id, "compacted", %{"trigger" => "auto"})

    assert payload(coordinator, "compacted")["trigger"] == "auto"
    assert %Session{status: "running"} = Sessions.get_session(coordinator.id)
  end

  test "a compaction that waits survives a restart of the session's process",
       %{coordinator: coordinator} do
    {:ok, :queued} = Coordinator.compact()

    [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, coordinator.id)
    :ok = DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)

    idle(coordinator)
    assert_receive {:harness, :compact, _, _}
    assert Server.via(coordinator.id)
  end

  test "a harness without compaction is refused", %{coordinator: coordinator} do
    harnesses = Application.get_env(:joseph, :harnesses)
    Application.put_env(:joseph, :harnesses, Map.put(harnesses, "bare", Joseph.Harness.Bare))
    on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)

    {:ok, _} = Sessions.cancel(coordinator.id)
    bare = running_session(%{kind: "coordinator", name: "coordinator", harness: "bare"})

    assert {:error, :not_supported} = Coordinator.compact()
    assert Coordinator.compact_unavailable(bare) =~ "cannot compact"
    assert Coordinator.compact_unavailable(Sessions.get_session(coordinator.id)) =~ "not running"
  end

  test "an ended session is refused", %{coordinator: coordinator} do
    {:ok, _} = Sessions.cancel(coordinator.id)
    assert {:error, {:closed, "cancelled"}} = Sessions.compact(coordinator.id)
  end
end
