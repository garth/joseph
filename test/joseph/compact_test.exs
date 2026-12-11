defmodule Joseph.CompactTest do
  @moduledoc """
  Compacting Joseph's conversation on request: the harness is asked once
  the agent is free, the command counts as taken only when the harness
  says the compaction began, nothing else is typed in while it waits or
  works, and the log says how it ended, for the request it names.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Coordinator
  alias Joseph.Harness
  alias Joseph.Harness.Fake
  alias Joseph.Sessions
  alias Joseph.Sessions.Server

  setup do
    stop_sessions_on_exit()
    Fake.observe()

    coordinator =
      running_session(%{kind: "coordinator", name: "coordinator", harness: "claude-code"})
      |> launched()

    %{coordinator: coordinator}
  end

  # As if the agent had been launched by this server, with its hooks.
  defp launched(session, hooks \\ Harness.hooks_version()) do
    {:ok, _} =
      Sessions.append_event(session.id, %{type: "harness_started", payload: %{hooks: hooks}})

    session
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

  defp events(session, type),
    do: Enum.filter(Sessions.list_events(session.id), &(&1.type == type))

  defp payload(session, type), do: session |> events(type) |> List.last() |> Map.fetch!(:payload)

  defp status(session), do: Sessions.get_session(session.id).status

  # Runs the server's regular check of the agent at once.
  defp check(session) do
    [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, session.id)
    Kernel.send(pid, :check_agent)
    # A call waits for the check to be handled.
    Sessions.pending_permissions(session.id)
  end

  # Stops the session's process, as a restart of the server would. The
  # next call starts it again from the log.
  defp restart(session) do
    [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, session.id)
    :ok = DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)
    Sessions.pending_permissions(session.id)
  end

  defp begun(session, trigger \\ "manual"),
    do: :ok = Sessions.signal(session.id, "compacting", %{"trigger" => trigger})

  defp done(session, trigger \\ "manual"),
    do: :ok = Sessions.signal(session.id, "compacted", %{"trigger" => trigger})

  defp put_env(key, value) do
    Application.put_env(:joseph, key, value)
    on_exit(fn -> Application.delete_env(:joseph, key) end)
  end

  test "an idle Joseph compacts at once and is free again when the harness says it is done",
       %{coordinator: coordinator} do
    idle(coordinator)

    assert {:ok, :running} = Coordinator.compact(%{device: nil})
    assert_receive {:harness, :compact, _, instructions}
    assert instructions == Coordinator.compact_instructions()

    assert status(coordinator) == "running"
    assert types(coordinator) == ["compact_requested", "compact_sent"]
    assert %{phase: :sent, attempts: 1} = Sessions.compact_state(coordinator.id)

    begun(coordinator)
    assert %{phase: :running} = Sessions.compact_state(coordinator.id)

    done(coordinator)

    assert status(coordinator) == "idle"

    assert types(coordinator) ==
             ["compact_requested", "compact_sent", "compact_started", "compacted"]

    request = hd(events(coordinator, "compact_requested")).seq

    for type <- ["compact_sent", "compact_started", "compacted"],
        do: assert(payload(coordinator, type)["request"] == request)

    assert payload(coordinator, "compacted")["trigger"] == "manual"
    assert Sessions.compact_state(coordinator.id) == nil
  end

  test "a busy Joseph compacts when its turn ends, before its next message",
       %{coordinator: coordinator} do
    assert {:ok, :queued} = Coordinator.compact()
    refute_receive {:harness, :compact, _, _}, 50
    assert %{phase: :queued} = Sessions.compact_state(coordinator.id)

    {:ok, _} = Coordinator.send_message("What is left to do?")
    refute_receive {:harness, :send, _, _}, 50

    idle(coordinator)
    assert_receive {:harness, :compact, _, _}
    refute_receive {:harness, :send, _, _}, 50
    assert status(coordinator) == "running"

    begun(coordinator)
    done(coordinator)
    assert_receive {:harness, :send, _, "What is left to do?"}
  end

  # Review finding: a message sent after Compact went in during the turn
  # that was running, in a harness that takes input mid-turn.
  test "a message sent after Compact does not overtake it in a harness that takes input mid-turn",
       %{coordinator: coordinator} do
    Fake.mid_turn(true)

    assert {:ok, :queued} = Coordinator.compact()
    {:ok, input} = Coordinator.send_message("After the compaction, please")
    assert input.state == "queued"
    check(coordinator)
    refute_receive {:harness, :interject, _, _}, 50

    idle(coordinator)
    assert_receive {:harness, :compact, _, _}
    refute_receive {:harness, :interject, _, _}, 50
    refute_receive {:harness, :send, _, _}, 50

    begun(coordinator)
    done(coordinator)
    assert_receive {:harness, :send, _, "After the compaction, please"}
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
    begun(coordinator)

    {:ok, _} = Coordinator.send_message("Are you there?")
    check(coordinator)
    refute_receive {:harness, :interject, _, _}, 50
    refute_receive {:harness, :send, _, _}, 50
  end

  # Review finding: Codex turns `/compact` down while its turn is still
  # ending, and a command that was typed counted as a compaction begun.
  test "a command the harness does not take up is typed again, then given up on",
       %{coordinator: coordinator} do
    put_env(:compact_confirm_after, 0)
    idle(coordinator)

    {:ok, :running} = Coordinator.compact()
    assert_receive {:harness, :compact, _, _}
    {:ok, _} = Coordinator.send_message("Next question")

    check(coordinator)
    assert_receive {:harness, :compact, _, _}
    assert %{phase: :sent, attempts: 2} = Sessions.compact_state(coordinator.id)
    assert payload(coordinator, "compact_sent")["attempt"] == 2

    check(coordinator)
    refute_receive {:harness, :compact, _, _}, 50
    assert payload(coordinator, "compact_failed")["reason"] == "not_started"
    assert_receive {:harness, :send, _, "Next question"}
  end

  test "a command taken up on the second try compacts as usual", %{coordinator: coordinator} do
    put_env(:compact_confirm_after, 0)
    idle(coordinator)

    {:ok, :running} = Coordinator.compact()
    check(coordinator)
    assert_receive {:harness, :compact, _, _}
    assert_receive {:harness, :compact, _, _}

    begun(coordinator)
    check(coordinator)
    refute_receive {:harness, :compact, _, _}, 50

    done(coordinator)
    assert status(coordinator) == "idle"
    assert Sessions.compact_state(coordinator.id) == nil
  end

  test "a compaction the harness turns down is written down and frees Joseph",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :running} = Coordinator.compact()
    {:ok, _} = Coordinator.send_message("Next question")

    Fake.refuses_compact("Not enough messages to compact.")
    check(coordinator)

    assert types(coordinator) == ["compact_requested", "compact_sent", "compact_failed"]
    failure = payload(coordinator, "compact_failed")
    assert failure["reason"] == "refused"
    assert failure["message"] == "Not enough messages to compact."

    # The message that waited goes in, which starts a turn.
    assert_receive {:harness, :send, _, "Next question"}
  end

  # Review finding: after a restart the refusal was looked for from when
  # the start was written down, which came after the command was typed.
  test "a refusal is looked for from before the command was typed, also after a restart",
       %{coordinator: coordinator} do
    idle(coordinator)
    before = DateTime.utc_now()
    {:ok, :running} = Coordinator.compact()
    [sent] = events(coordinator, "compact_sent")
    assert DateTime.compare(sent.inserted_at, before) != :lt

    restart(coordinator)
    check(coordinator)
    assert_receive {:harness, :compact_failure, _, since}
    assert since == sent.inserted_at
  end

  test "a compaction that takes too long is given up on", %{coordinator: coordinator} do
    put_env(:compact_timeout, 0)

    idle(coordinator)
    {:ok, :running} = Coordinator.compact()
    check(coordinator)

    assert payload(coordinator, "compact_failed")["reason"] == "timeout"
    assert status(coordinator) == "idle"
  end

  # Review finding: the caller was told the compaction was queued.
  test "a harness that cannot type the command says so, and leaves Joseph free",
       %{coordinator: coordinator} do
    idle(coordinator)
    Fake.fail([:compact])

    assert {:error, {:harness, :fake_failure}} = Coordinator.compact()
    assert payload(coordinator, "compact_failed")["reason"] == "harness_error"
    assert status(coordinator) == "idle"
    refute "compact_started" in types(coordinator)
    assert Sessions.compact_state(coordinator.id) == nil
  end

  test "a compaction the harness makes of its own accord is written down",
       %{coordinator: coordinator} do
    begun(coordinator, "auto")
    done(coordinator, "auto")

    assert payload(coordinator, "compacted")["trigger"] == "auto"
    assert status(coordinator) == "running"
  end

  # Review finding: an automatic compaction hid a request that waited, and
  # after a restart the request was never carried out.
  test "a compaction of the harness's own accord does not end one that was asked for",
       %{coordinator: coordinator} do
    {:ok, :queued} = Coordinator.compact()

    begun(coordinator, "auto")
    done(coordinator, "auto")
    assert %{phase: :queued} = Sessions.compact_state(coordinator.id)

    restart(coordinator)
    idle(coordinator)
    assert_receive {:harness, :compact, _, _}

    # One that comes while the command waits to be taken up does not end
    # it either.
    begun(coordinator, "auto")
    done(coordinator, "auto")
    assert %{phase: :sent} = Sessions.compact_state(coordinator.id)
    assert status(coordinator) == "running"

    begun(coordinator)
    done(coordinator)
    assert Sessions.compact_state(coordinator.id) == nil
    assert status(coordinator) == "idle"
  end

  # Review finding: a compaction that timed out and ended later was put
  # down to the next request, which it then ended.
  test "a compaction given up on that ends later does not end the next one",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :running} = Coordinator.compact()
    begun(coordinator)
    [%{seq: first}] = events(coordinator, "compact_requested")

    put_env(:compact_timeout, 0)
    check(coordinator)
    assert payload(coordinator, "compact_failed")["open"] == true
    Application.delete_env(:joseph, :compact_timeout)
    assert status(coordinator) == "idle"

    {:ok, :running} = Coordinator.compact()
    [_, %{seq: second}] = events(coordinator, "compact_requested")

    # The first one ends after all, and so says nothing about the second.
    done(coordinator)
    late = payload(coordinator, "compacted")
    assert late["request"] == first
    assert late["late"] == true
    assert %{phase: :sent, request: %{seq: ^second}} = Sessions.compact_state(coordinator.id)
    assert status(coordinator) == "running"

    begun(coordinator)
    done(coordinator)
    assert payload(coordinator, "compacted")["request"] == second
    assert status(coordinator) == "idle"
  end

  test "a compaction given up on is still known to be open after a restart",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :running} = Coordinator.compact()
    begun(coordinator)
    [%{seq: first}] = events(coordinator, "compact_requested")

    put_env(:compact_timeout, 0)
    check(coordinator)
    Application.delete_env(:joseph, :compact_timeout)
    {:ok, :running} = Coordinator.compact()

    restart(coordinator)
    done(coordinator)
    assert payload(coordinator, "compacted")["request"] == first
    assert %{phase: :sent} = Sessions.compact_state(coordinator.id)
  end

  # Review finding: an agent gone during a restart was resumed with the
  # next message, and the old compaction then timed out and set the new
  # turn idle.
  test "a compaction whose agent has gone ends before the agent is resumed",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :running} = Coordinator.compact()
    begun(coordinator)
    {:ok, _} = Coordinator.send_message("Still there?")

    Fake.exited(true)
    restart(coordinator)
    assert_receive {:harness, :resume, _, "Still there?"}
    assert payload(coordinator, "compact_failed")["reason"] == "interrupted"
    assert status(coordinator) == "running"

    # The resumed agent has this server's hooks.
    assert payload(coordinator, "harness_resumed")["hooks"] == Harness.hooks_version()
    assert Sessions.hooks_version(coordinator.id) == Harness.hooks_version()

    Fake.exited(false)
    put_env(:compact_timeout, 0)
    check(coordinator)
    assert status(coordinator) == "running"
    assert length(events(coordinator, "compact_failed")) == 1
  end

  test "a turn that ends late does not let input in while the agent compacts",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :running} = Coordinator.compact()
    {:ok, _} = Coordinator.send_message("Wait for it")

    # A `Stop` from the turn before, held up on the way.
    idle(coordinator)
    assert status(coordinator) == "idle"
    refute_receive {:harness, :send, _, _}, 50

    begun(coordinator)
    done(coordinator)
    assert_receive {:harness, :send, _, "Wait for it"}
    # The compaction leaves alone a status it did not set.
    refute Enum.any?(
             events(coordinator, "status_changed"),
             &(&1.payload["reason"] == "compacted")
           )
  end

  # Review finding: the command was typed before anything was written,
  # so a crash in between typed it again after the restart.
  test "a command typed just before a restart is not typed again at once",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :running} = Coordinator.compact()
    assert_receive {:harness, :compact, _, _}

    restart(coordinator)
    check(coordinator)
    refute_receive {:harness, :compact, _, _}, 50

    begun(coordinator)
    done(coordinator)
    assert status(coordinator) == "idle"
    assert Sessions.compact_state(coordinator.id) == nil
  end

  test "the command is written down as sent before it is typed", %{coordinator: coordinator} do
    idle(coordinator)
    Fake.fail([:compact])
    {:error, _} = Coordinator.compact()
    assert types(coordinator) == ["compact_requested", "compact_sent", "compact_failed"]
  end

  test "a compaction that waits survives a restart of the session's process",
       %{coordinator: coordinator} do
    {:ok, :queued} = Coordinator.compact()

    restart(coordinator)

    idle(coordinator)
    assert_receive {:harness, :compact, _, _}
    assert Server.via(coordinator.id)
  end

  test "a session that ends gives up the compaction asked of it", %{coordinator: coordinator} do
    {:ok, :queued} = Coordinator.compact()
    {:ok, _} = Sessions.cancel(coordinator.id)

    assert payload(coordinator, "compact_failed")["reason"] == "interrupted"
    assert Sessions.compact_state(coordinator.id) == nil
  end

  # Review finding: an agent launched before the upgrade has no hook that
  # says a compaction began or ended.
  test "an agent launched before the compaction hooks is refused, with a reason",
       %{coordinator: coordinator} do
    {:ok, _} = Sessions.cancel(coordinator.id)

    old =
      running_session(%{kind: "coordinator", name: "coordinator", harness: "claude-code"})
      |> launched(0)

    assert Sessions.hooks_version(old.id) == 0
    assert {:error, :old_hooks} = Coordinator.compact()
    assert Coordinator.compact_unavailable(Sessions.get_session(old.id)) =~ "Reset"
    refute_receive {:harness, :compact, _, _}, 50

    # Nothing written at all is just as old.
    {:ok, _} = Sessions.cancel(old.id)
    running_session(%{kind: "coordinator", name: "coordinator", harness: "claude-code"})
    assert {:error, :old_hooks} = Coordinator.compact()
  end

  test "a launch writes down the version of the hooks", %{coordinator: coordinator} do
    {:ok, _} = Sessions.cancel(coordinator.id)
    {:ok, session} = Coordinator.ensure_started()
    assert_receive {:harness, :start, _, _}
    assert Sessions.hooks_version(session.id) == Harness.hooks_version()
  end

  test "a press for a conversation that was reset compacts nothing",
       %{coordinator: coordinator} do
    assert {:error, :conversation_changed} = Coordinator.compact(%{session_id: "elsewhere"})
    assert types(coordinator) == []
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
