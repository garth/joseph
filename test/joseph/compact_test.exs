defmodule Joseph.CompactTest do
  @moduledoc """
  Compacting Joseph's conversation on request: the harness is asked once
  the agent is free, and only once; the command counts as taken only when
  the harness says the compaction began; nothing else is typed in while
  it waits or works, and never for longer than its deadline; the session's
  status follows the agent's turns alone; and the log says how it ended,
  for the request it names.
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

  # The changes of status a compaction made, which should be none.
  defp compaction_statuses(session) do
    for %{payload: %{"reason" => reason}} <- events(session, "status_changed"),
        String.starts_with?(reason || "", "compact"),
        do: reason
  end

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

  defp begun(session, trigger \\ "manual", turn \\ nil),
    do: :ok = Sessions.signal(session.id, "compacting", hook(trigger, turn))

  defp done(session, trigger \\ "manual", turn \\ nil),
    do: :ok = Sessions.signal(session.id, "compacted", hook(trigger, turn))

  # What a harness's hook sends: Codex names the turn, Claude Code does not.
  defp hook(trigger, nil), do: %{"trigger" => trigger}
  defp hook(trigger, turn), do: %{"trigger" => trigger, "turn_id" => turn}

  # The next call the harness had, whatever it was.
  defp next_call do
    receive do
      {:harness, :compact_failure, _, _} -> next_call()
      {:harness, operation, _, argument} -> {operation, argument}
    after
      500 -> :none
    end
  end

  defp put_env(key, value) do
    Application.put_env(:joseph, key, value)
    on_exit(fn -> Application.delete_env(:joseph, key) end)
  end

  test "an idle Joseph compacts at once, and its status is left alone",
       %{coordinator: coordinator} do
    idle(coordinator)

    assert {:ok, :sent} = Coordinator.compact(%{device: nil})
    assert_receive {:harness, :compact, _, instructions}
    assert instructions == Coordinator.compact_instructions()

    assert types(coordinator) == ["compact_requested", "compact_sent"]
    assert %{phase: :sent} = Sessions.compact_state(coordinator.id)

    begun(coordinator)
    assert %{phase: :started} = Sessions.compact_state(coordinator.id)

    done(coordinator)

    assert types(coordinator) ==
             ["compact_requested", "compact_sent", "compact_started", "compacted"]

    request = hd(events(coordinator, "compact_requested")).seq

    for type <- ["compact_sent", "compact_started", "compacted"],
        do: assert(payload(coordinator, type)["request"] == request)

    assert payload(coordinator, "compacted")["trigger"] == "manual"
    assert Sessions.compact_state(coordinator.id) == nil
    assert status(coordinator) == "idle"
    assert compaction_statuses(coordinator) == []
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

    begun(coordinator)
    done(coordinator)
    assert_receive {:harness, :send, _, "What is left to do?"}
  end

  # First review: a message sent after Compact went in during the turn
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

  # Second review: a request that waited for a turn whose `Stop` never
  # came (Claude Code ends a turn a person interrupts without one) held
  # every message back for ever, also across a restart.
  test "a compaction that waits for a turn that never ends gives way to the input it held",
       %{coordinator: coordinator} do
    Fake.mid_turn(true)

    assert {:ok, :queued} = Coordinator.compact()
    {:ok, _} = Coordinator.send_message("Are you still there?")
    check(coordinator)
    restart(coordinator)
    check(coordinator)
    refute_receive {:harness, :interject, _, _}, 50

    put_env(:compact_timeout, 0)
    check(coordinator)

    assert payload(coordinator, "compact_failed")["reason"] == "busy"
    assert_receive {:harness, :interject, _, "Are you still there?"}
    refute_receive {:harness, :compact, _, _}, 50
    assert Sessions.compact_state(coordinator.id) == nil
  end

  test "a deadline that passed while the server was away is kept to when it starts again",
       %{coordinator: coordinator} do
    assert {:ok, :queued} = Coordinator.compact()
    {:ok, _} = Coordinator.send_message("Hello?")

    put_env(:compact_timeout, 0)
    restart(coordinator)

    assert payload(coordinator, "compact_failed")["reason"] == "busy"
    idle(coordinator)
    assert_receive {:harness, :send, _, "Hello?"}
    refute_receive {:harness, :compact, _, _}, 50
  end

  test "asking again while one is under way does not ask twice", %{coordinator: coordinator} do
    assert {:ok, :queued} = Coordinator.compact()
    assert {:ok, :queued} = Coordinator.compact()
    assert types(coordinator) == ["compact_requested"]

    idle(coordinator)
    assert_receive {:harness, :compact, _, _}
    assert {:ok, :sent} = Coordinator.compact()
    begun(coordinator)
    assert {:ok, :started} = Coordinator.compact()
    refute_receive {:harness, :compact, _, _}, 50
    assert length(events(coordinator, "compact_requested")) == 1
  end

  # Second review: only a request still under way was matched to its key.
  test "a request repeated with its idempotency key asks for nothing new",
       %{coordinator: coordinator} do
    idle(coordinator)

    assert {:ok, :sent} = Coordinator.compact(%{idempotency_key: "press-1"})
    assert {:ok, :sent} = Coordinator.compact(%{idempotency_key: "press-1"})
    begun(coordinator)
    done(coordinator)

    assert {:ok, :ended} = Coordinator.compact(%{idempotency_key: "press-1"})
    assert_receive {:harness, :compact, _, _}
    refute_receive {:harness, :compact, _, _}, 50
    assert length(events(coordinator, "compact_requested")) == 1

    # Another key is another request.
    assert {:ok, :sent} = Coordinator.compact(%{idempotency_key: "press-2"})
    assert_receive {:harness, :compact, _, _}
  end

  test "nothing is typed in while the agent compacts", %{coordinator: coordinator} do
    Fake.mid_turn(true)
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
    begun(coordinator)

    {:ok, _} = Coordinator.send_message("Are you there?")
    check(coordinator)
    refute_receive {:harness, :interject, _, _}, 50
    refute_receive {:harness, :send, _, _}, 50
  end

  # First review: Codex turns `/compact` down while its turn is still
  # ending. Second review: typing it again, or pressing Enter on what
  # Codex left in its prompt, could compact twice or send the next
  # message after the command.
  test "a command the harness does not take up is typed once, taken back, then given up on",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
    assert_receive {:harness, :compact, _, _}
    {:ok, _} = Coordinator.send_message("Next question")
    check(coordinator)
    refute_receive {:harness, :send, _, _}, 50

    put_env(:compact_confirm_after, 0)
    restart(coordinator)
    check(coordinator)

    assert payload(coordinator, "compact_failed")["reason"] == "not_started"
    # The command is taken back before the message goes in after it.
    assert next_call() == {:withdraw_compact, nil}
    assert next_call() == {:send, "Next question"}
    refute_receive {:harness, :compact, _, _}, 50
    assert length(events(coordinator, "compact_sent")) == 1
  end

  # Second review: a command the harness took, whose hooks were lost
  # while the server was away, was typed a second time.
  test "a command typed just before a restart is never typed again", %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
    assert_receive {:harness, :compact, _, _}

    restart(coordinator)
    check(coordinator)
    refute_receive {:harness, :compact, _, _}, 50

    begun(coordinator)
    done(coordinator)
    assert Sessions.compact_state(coordinator.id) == nil
    assert length(events(coordinator, "compact_sent")) == 1
  end

  test "the command is written down as sent before it is typed", %{coordinator: coordinator} do
    idle(coordinator)
    Fake.during(:compact, &Sessions.compact_state(&1.id).phase)

    {:ok, :sent} = Coordinator.compact()
    assert_receive {:harness, :during, :compact, :sent}
  end

  test "a compaction the harness turns down is written down and frees Joseph",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
    begun(coordinator)
    {:ok, _} = Coordinator.send_message("Next question")

    Fake.refuses_compact("Not enough messages to compact.")
    check(coordinator)

    failure = payload(coordinator, "compact_failed")
    assert failure["reason"] == "refused"
    assert failure["message"] == "Not enough messages to compact."

    # The message that waited goes in, which starts a turn.
    assert_receive {:harness, :send, _, "Next question"}
  end

  # First review: after a restart the refusal was looked for from when
  # the start was written down, which came after the command was typed.
  test "a refusal is looked for from when the command was typed, also after a restart",
       %{coordinator: coordinator} do
    idle(coordinator)
    before = DateTime.utc_now()
    {:ok, :sent} = Coordinator.compact()
    [sent] = events(coordinator, "compact_sent")
    assert DateTime.compare(sent.inserted_at, before) != :lt
    begun(coordinator)

    restart(coordinator)
    assert_receive {:harness, :compact_failure, _, since}
    assert since == sent.inserted_at
  end

  test "a compaction that takes too long is given up on", %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
    begun(coordinator)

    put_env(:compact_timeout, 0)
    check(coordinator)

    assert payload(coordinator, "compact_failed")["reason"] == "timeout"
    assert status(coordinator) == "idle"
  end

  # First review: the caller was told the compaction was queued.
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
    refute Map.has_key?(payload(coordinator, "compacted"), "request")
    assert status(coordinator) == "running"
  end

  # First review: an automatic compaction hid a request that waited, and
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

    begun(coordinator)
    done(coordinator)
    assert Sessions.compact_state(coordinator.id) == nil
  end

  # Second review: once the start was recorded, any completion ended the
  # request, whatever its trigger and turn.
  test "only a manual completion in the turn that began ends the request",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
    begun(coordinator, "manual", "turn-1")
    assert payload(coordinator, "compact_started")["turn"] == "turn-1"

    done(coordinator, "auto", "turn-9")
    assert %{phase: :started} = Sessions.compact_state(coordinator.id)

    done(coordinator, "manual", "turn-2")
    assert %{phase: :started} = Sessions.compact_state(coordinator.id)

    # The turn is read back after a restart.
    restart(coordinator)
    done(coordinator, "manual", "turn-2")
    assert %{phase: :started, turn: "turn-1"} = Sessions.compact_state(coordinator.id)

    done(coordinator, "manual", "turn-1")
    assert Sessions.compact_state(coordinator.id) == nil
    assert payload(coordinator, "compacted")["request"]
    assert length(events(coordinator, "compacted")) == 4
  end

  # Second review: a completion of a compaction given up on, which came
  # after the next one began, ended that one; and a completion while the
  # command waited to be taken up was put down to it.
  test "a compaction given up on that ends later does not end the next one",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
    begun(coordinator, "manual", "turn-a")

    put_env(:compact_timeout, 0)
    check(coordinator)
    assert payload(coordinator, "compact_failed")["reason"] == "timeout"
    Application.delete_env(:joseph, :compact_timeout)

    {:ok, :sent} = Coordinator.compact()
    [_, %{seq: second}] = events(coordinator, "compact_requested")

    # The first one ends while the second waits to be taken up.
    done(coordinator, "manual", "turn-a")
    assert %{phase: :sent, request: %{seq: ^second}} = Sessions.compact_state(coordinator.id)
    refute Map.has_key?(payload(coordinator, "compacted"), "request")

    # Or after the second has begun.
    begun(coordinator, "manual", "turn-b")
    done(coordinator, "manual", "turn-a")
    assert %{phase: :started, request: %{seq: ^second}} = Sessions.compact_state(coordinator.id)

    done(coordinator, "manual", "turn-b")
    assert payload(coordinator, "compacted")["request"] == second
    assert Sessions.compact_state(coordinator.id) == nil
  end

  test "a /compact someone typed in the terminal while a request waits does for it",
       %{coordinator: coordinator} do
    {:ok, :queued} = Coordinator.compact()

    begun(coordinator)
    assert %{phase: :started} = Sessions.compact_state(coordinator.id)
    idle(coordinator)
    refute_receive {:harness, :compact, _, _}, 50

    done(coordinator)
    assert Sessions.compact_state(coordinator.id) == nil
    refute "compact_sent" in types(coordinator)
  end

  # Second review: a turn that began while the compaction held the
  # session's `running` was not seen, and the compaction's end then set
  # that turn idle.
  test "a turn that begins while the agent compacts is not ended by the compaction",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
    begun(coordinator)

    # Someone types a message in the terminal.
    :ok = Sessions.signal(coordinator.id, "turn_started")
    assert status(coordinator) == "running"

    put_env(:compact_timeout, 0)
    check(coordinator)

    assert payload(coordinator, "compact_failed")["reason"] == "timeout"
    assert status(coordinator) == "running"
    assert compaction_statuses(coordinator) == []
  end

  test "a turn that ends late does not let input in while the agent compacts",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
    {:ok, _} = Coordinator.send_message("Wait for it")

    # A `Stop` from the turn before, held up on the way.
    idle(coordinator)
    assert status(coordinator) == "idle"
    refute_receive {:harness, :send, _, _}, 50

    begun(coordinator)
    done(coordinator)
    assert_receive {:harness, :send, _, "Wait for it"}
    assert compaction_statuses(coordinator) == []
  end

  test "a compaction whose agent has gone is given up on, and the agent resumed",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
    begun(coordinator)
    {:ok, _} = Coordinator.send_message("Still there?")

    Fake.exited(true)
    check(coordinator)
    assert payload(coordinator, "compact_failed")["reason"] == "interrupted"
    assert_receive {:harness, :resume, _, "Still there?"}
  end

  # First review: an agent gone during a restart was resumed with the
  # next message, and the old compaction then timed out and set the new
  # turn idle.
  test "a compaction whose agent went during a restart ends before the agent is resumed",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, :sent} = Coordinator.compact()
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

  # Second review: the version of a resumed agent's hooks was written
  # after it was launched, so a crash in between left the old one.
  test "the hooks of an agent launched again are written down before the launch",
       %{coordinator: coordinator} do
    {:ok, _} = Sessions.cancel(coordinator.id)

    old =
      running_session(%{kind: "coordinator", name: "coordinator", harness: "claude-code"})
      |> launched(0)
      |> idle()

    Fake.exited(true)
    Fake.during(:resume, &Sessions.hooks_version(&1.id))
    {:ok, _} = Coordinator.send_message("Wake up")

    assert_receive {:harness, :during, :resume, version}
    assert version == Harness.hooks_version()
    assert Sessions.hooks_version(old.id) == Harness.hooks_version()
  end

  test "a compaction that waits survives a restart of the session's process",
       %{coordinator: coordinator} do
    {:ok, :queued} = Coordinator.compact()

    restart(coordinator)

    idle(coordinator)
    assert_receive {:harness, :compact, _, _}
    assert Server.via(coordinator.id)
  end

  # Second review: the failure came after the change of status, by which
  # time the page no longer followed the session.
  test "a session that ends gives up the compaction before its status changes",
       %{coordinator: coordinator} do
    {:ok, :queued} = Coordinator.compact()
    {:ok, _} = Sessions.cancel(coordinator.id)

    assert payload(coordinator, "compact_failed")["reason"] == "interrupted"
    assert Sessions.compact_state(coordinator.id) == nil

    [failed] = events(coordinator, "compact_failed")

    cancelled =
      Enum.find(events(coordinator, "status_changed"), &(&1.payload["to"] == "cancelled"))

    assert failed.seq < cancelled.seq
  end

  # A log this server would not write: a request with no payload, a start
  # with no command typed, and events that name no request or nonsense.
  test "a compaction history that makes no sense neither crashes the server nor holds input",
       %{coordinator: coordinator} do
    idle(coordinator)
    {:ok, requested} = Sessions.append_event(coordinator.id, %{type: "compact_requested"})

    for {type, payload} <- [
          {"compact_sent", nil},
          {"compact_started", %{"request" => requested.seq}},
          {"compacted", %{"request" => "garbage"}},
          {"compact_failed", %{"reason" => "refused"}}
        ],
        do: {:ok, _} = Sessions.append_event(coordinator.id, %{type: type, payload: payload})

    restart(coordinator)
    check(coordinator)
    assert %{phase: :started, sent_at: nil} = Sessions.compact_state(coordinator.id)

    {:ok, _} = Coordinator.send_message("Hello")
    put_env(:compact_timeout, 0)
    check(coordinator)

    assert payload(coordinator, "compact_failed")["request"] == requested.seq
    assert_receive {:harness, :send, _, "Hello"}
  end

  # First review: an agent launched before the upgrade has no hook that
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
