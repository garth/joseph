defmodule Joseph.HarnessTest do
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP.{Protocol, Tools}
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Server, Session}

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    :ok
  end

  defp harness_session, do: create_session(%{harness: "claude-code"})

  # A started session whose agent has finished its first turn.
  defp idle_session do
    session = harness_session()
    {:ok, _} = Sessions.start(session.id)
    :ok = Sessions.signal(session.id, "ready")
    Sessions.get_session(session.id)
  end

  defp status(session), do: Sessions.get_session(session.id).status
  defp types(session), do: session.id |> Sessions.list_events() |> Enum.map(& &1.type)

  describe "models and effort levels" do
    test "check/3 allows what the harness takes, and nothing for either" do
      assert :ok = Joseph.Harness.check("claude-code", nil, nil)
      assert :ok = Joseph.Harness.check("claude-code", "opus", "max")
      assert :ok = Joseph.Harness.check("claude-code", "claude-opus-5-5", nil)

      assert {:error, {:unsupported, :model, "claude-code", "gpt-9", _}} =
               Joseph.Harness.check("claude-code", "gpt-9", "max")

      assert {:error, {:unsupported, :effort, "claude-code", "extreme", _}} =
               Joseph.Harness.check("claude-code", "opus", "extreme")

      assert {:error, {:unknown_harness, "codex"}} = Joseph.Harness.check("codex", nil, nil)
    end

    test "setting/1 reads default and nothing as the harness's own choice" do
      assert Joseph.Harness.setting(" Opus ") == "Opus"
      assert Joseph.Harness.setting("Default") == nil
      assert Joseph.Harness.setting("  ") == nil
      assert Joseph.Harness.setting(nil) == nil
    end

    test "summary/0 says what each harness takes" do
      assert Joseph.Harness.summary() ==
               "- claude-code. Models: fable, opus, sonnet, haiku, or a full model name " <>
                 "beginning claude-. Effort levels: low, medium, high, xhigh, max."
    end

    test "a pattern's hint reads well with a list of models and without one" do
      hint = "or a full model name beginning gpt- or codex-"
      with_list = %{models: ~w(gpt-5.5 gpt-5.4), efforts: ~w(low high), model_hint: hint}
      without = %{with_list | models: []}

      assert Joseph.Harness.refusal({:unsupported, :model, "codex", "x", with_list}) ==
               "the codex harness has no model called x. Models: gpt-5.5, gpt-5.4, " <>
                 "or a full model name beginning gpt- or codex-."

      assert Joseph.Harness.refusal({:unsupported, :model, "codex", "x", without}) ==
               "the codex harness has no model called x. Models: any full model name " <>
                 "beginning gpt- or codex-."

      assert Joseph.Harness.model_choices(%{models: [], efforts: []}) == nil
    end

    test "Claude Code takes its short model names, full names and effort levels" do
      options = Joseph.Harness.ClaudeCode.options()

      assert options.models == ~w(fable opus sonnet haiku)
      assert options.efforts == ~w(low medium high xhigh max)
      assert Regex.match?(options.model_pattern, "claude-opus-5-5")
      assert Regex.match?(options.model_pattern, "claude-sonnet-5-5[1m]")
      refute Regex.match?(options.model_pattern, "gpt-9")
      refute Regex.match?(options.model_pattern, "claude-opus; rm -rf")
    end
  end

  # The server stopped while the agent was being resumed with a message, and
  # came back when that launch had used up its time.
  test "a message whose launch in the sandbox failed fails the task and is not typed in" do
    session = idle_session()
    Fake.launched({:error, {:sandbox, :opencode_import_timeout}})

    capture_log(fn ->
      Sessions.send_input(session.id, %{body: "Next", sender: "user"})
      :sys.get_state(GenServer.whereis(Server.via(session.id)))
    end)

    assert status(session) == "failed"
    refute_received {:harness, :send, _id, "Next"}
    refute Enum.find(Sessions.list_inputs(session.id), &(&1.body == "Next")).state == "delivered"

    assert %{payload: %{"reason" => reason}} =
             Enum.find(Sessions.list_events(session.id), &(&1.type == "harness_error"))

    assert reason == Joseph.Sandbox.explain(:opencode_import_timeout)
  end

  describe "what is in use" do
    test "is recorded when a signal shows it, and once for each change" do
      session = idle_session()
      assert %Session{model_in_use: nil, effort_in_use: nil} = session

      :ok = Sessions.signal(session.id, "turn_started", %{"prompt" => "go"})
      refute "settings_in_use" in types(session)

      data = %{"model" => "claude-opus-5-5", "effort" => "high"}
      :ok = Sessions.signal(session.id, "turn_ended", data)

      assert %Session{model_in_use: "claude-opus-5-5", effort_in_use: "high", status: "idle"} =
               Sessions.get_session(session.id)

      assert %{payload: %{"model" => "claude-opus-5-5", "effort" => "high"}} =
               Enum.find(Sessions.list_events(session.id), &(&1.type == "settings_in_use"))

      :ok = Sessions.signal(session.id, "turn_started", %{})
      :ok = Sessions.signal(session.id, "turn_ended", data)
      assert Enum.count(types(session), &(&1 == "settings_in_use")) == 1

      # A signal that shows only one of them leaves the other as it was.
      :ok = Sessions.signal(session.id, "turn_started", %{})
      :ok = Sessions.signal(session.id, "turn_ended", %{"effort" => "low"})

      assert %Session{model_in_use: "claude-opus-5-5", effort_in_use: "low"} =
               Sessions.get_session(session.id)
    end

    defp check(session) do
      pid = GenServer.whereis(Server.via(session.id))
      Kernel.send(pid, :check_agent)
      # A call is answered after the message above has been handled.
      Sessions.pending_permissions(session.id)
    end

    # A worker does its task in one turn and completes inside it, so no
    # signal that ends a turn ever comes.
    test "is recorded during a turn, with no signal, and followed when it changes" do
      session = harness_session()
      {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
      {:ok, %Session{status: "running"}} = Sessions.start(session.id)

      # Nothing is known before the agent's first reply.
      check(session)
      assert %Session{model_in_use: nil, effort_in_use: nil} = Sessions.get_session(session.id)
      refute "settings_in_use" in types(session)

      Fake.runs_with(%{"model" => "claude-fable-5-2", "effort" => "medium"})
      check(session)

      assert %Session{model_in_use: "claude-fable-5-2", effort_in_use: "medium"} =
               Sessions.get_session(session.id)

      # The same again writes nothing.
      check(session)
      assert Enum.count(types(session), &(&1 == "settings_in_use")) == 1

      # With both known the harness is asked once in a while, not every time.
      Fake.runs_with(%{"model" => "claude-fable-5-2", "effort" => "high"})
      check(session)
      assert Sessions.get_session(session.id).effort_in_use == "medium"

      Application.put_env(:joseph, :in_use_interval, 0)
      on_exit(fn -> Application.delete_env(:joseph, :in_use_interval) end)
      check(session)
      assert Sessions.get_session(session.id).effort_in_use == "high"

      # A session that is not in a turn is left alone.
      :ok = Sessions.signal(session.id, "turn_ended", %{})
      Fake.runs_with(%{"model" => "claude-opus-5-5"})
      check(session)
      assert Sessions.get_session(session.id).model_in_use == "claude-fable-5-2"
    end

    test "is read once more when the session closes" do
      session = harness_session()
      {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
      {:ok, %Session{status: "running"}} = Sessions.start(session.id)

      Fake.runs_with(%{"model" => "claude-fable-5-2", "effort" => "medium"})

      assert {:ok, %Session{status: "completed", model_in_use: "claude-fable-5-2"}} =
               Sessions.set_status(session.id, "completed")

      assert %Session{model_in_use: "claude-fable-5-2", effort_in_use: "medium"} =
               Sessions.get_session(session.id)
    end

    test "backfill_in_use/0 fills in closed sessions the harness still knows about" do
      known = harness_session()
      {:ok, _} = Sessions.start(known.id)
      {:ok, _} = Sessions.cancel(known.id)

      never_started = harness_session()
      {:ok, _} = Sessions.cancel(never_started.id)

      # Nothing to find, nothing written.
      assert Sessions.backfill_in_use() == 0
      refute "settings_in_use" in types(known)

      Fake.runs_with(%{"model" => "claude-opus-5-5", "effort" => "high"})
      assert Sessions.backfill_in_use() == 1

      assert %Session{model_in_use: "claude-opus-5-5", effort_in_use: "high", status: "cancelled"} =
               Sessions.get_session(known.id)

      assert %Session{model_in_use: nil} = Sessions.get_session(never_started.id)

      # A second run has nothing left to do.
      assert Sessions.backfill_in_use() == 0
      assert Enum.count(types(known), &(&1 == "settings_in_use")) == 1
    end

    test "an ended conversation of Joseph's is left as it ended" do
      {:ok, joseph} = Joseph.Coordinator.ensure_started()
      {:ok, _} = Joseph.Coordinator.restart()
      before = types(joseph)

      Fake.runs_with(%{"model" => "claude-opus-5-5", "effort" => "high"})
      assert Sessions.backfill_in_use() == 0
      {:ok, _} = Sessions.refresh_in_use(joseph.id)

      assert types(joseph) == before
      assert %Session{model_in_use: nil, status: "cancelled"} = Sessions.get_session(joseph.id)
    end
  end

  describe "start/2" do
    test "launches the agent with the oldest queued input as its brief" do
      session = harness_session()
      id = session.id
      {:ok, _} = Sessions.send_input(id, %{body: "the brief", sender: "user"})
      {:ok, _} = Sessions.send_input(id, %{body: "second", sender: "user"})

      assert {:ok, %Session{status: "running", native_session_id: "native-" <> ^id}} =
               Sessions.start(id)

      assert_received {:harness, :start, ^id, "the brief"}

      assert [%Input{state: "delivered"}, %Input{state: "queued"}] = Sessions.list_inputs(id)
      assert "harness_started" in types(session)
    end

    test "without a brief the session waits for the harness to be ready" do
      session = harness_session()
      id = session.id

      assert {:ok, %Session{status: "starting"}} = Sessions.start(id)
      assert_received {:harness, :start, ^id, nil}

      :ok = Sessions.signal(id, "ready")
      assert status(session) == "idle"
    end

    test "changes nothing when the session has already started" do
      session = harness_session()
      {:ok, _} = Sessions.start(session.id)
      before = types(session)

      assert {:ok, %Session{status: "starting"}} = Sessions.start(session.id)
      assert types(session) == before
    end

    test "needs a configured harness and an open session" do
      manual = create_session()
      assert {:error, {:unknown_harness, nil}} = Sessions.start(manual.id)

      {:ok, _} = Sessions.cancel(manual.id)
      assert {:error, {:invalid_transition, "cancelled", "starting"}} = Sessions.start(manual.id)
    end

    # An adapter waits up to ten seconds for a launcher to run.
    test "a launch may take longer than a call's usual five seconds" do
      Fake.slow_start(5_200)
      session = harness_session()

      assert {:ok, %Session{status: "starting"}} = Sessions.start(session.id)
    end

    test "a launch that fails leaves the session failed" do
      Fake.fail([:start])
      session = harness_session()
      id = session.id

      assert {:ok, %Session{status: "failed"}} = Sessions.start(id)
      assert "harness_error" in types(session)
      assert_received {:harness, :stop, ^id, nil}
    end
  end

  describe "turns" do
    test "each queued input is sent when the turn before it ends" do
      session = idle_session()
      id = session.id

      {:ok, _} = Sessions.send_input(id, %{body: "one", sender: "user"})
      {:ok, _} = Sessions.send_input(id, %{body: "two", sender: "user"})

      assert_received {:harness, :send, ^id, "one"}
      refute_received {:harness, :send, ^id, "two"}
      assert status(session) == "running"

      :ok = Sessions.signal(id, "turn_ended")
      assert_received {:harness, :send, ^id, "two"}
      assert status(session) == "running"

      :ok = Sessions.signal(id, "turn_ended")
      assert status(session) == "idle"
    end

    test "a prompt typed into the terminal starts a turn" do
      session = idle_session()

      :ok = Sessions.signal(session.id, "turn_started")
      assert status(session) == "running"
    end

    test "the end of a turn does not cancel a request for input" do
      session = idle_session()
      {:ok, _} = Sessions.set_status(session.id, "running")
      {:ok, _} = Sessions.set_status(session.id, "waiting_input")

      :ok = Sessions.signal(session.id, "turn_ended")
      assert status(session) == "waiting_input"
    end

    test "a failed send leaves the session failed" do
      session = idle_session()
      Fake.fail([:send])

      {:ok, _} = Sessions.send_input(session.id, %{body: "one", sender: "user"})

      assert status(session) == "failed"
      assert "harness_error" in types(session)
    end

    test "an agent whose process has gone is resumed with the input" do
      session = idle_session()
      id = session.id
      Fake.exited(true)

      {:ok, _} = Sessions.send_input(id, %{body: "one", sender: "user"})

      assert_received {:harness, :resume, ^id, "one"}
      refute_received {:harness, :send, ^id, _}
      assert status(session) == "running"
    end
  end

  describe "signals" do
    test "a notification is written to the log" do
      session = idle_session()

      :ok = Sessions.signal(session.id, "notification", %{"message" => "Permission needed"})

      assert %{type: "harness_notification", payload: %{"message" => "Permission needed"}} =
               List.last(Sessions.list_events(session.id))
    end

    test "an unknown signal is refused" do
      session = idle_session()
      assert {:error, {:unknown_signal, "dance"}} = Sessions.signal(session.id, "dance")
    end

    test "arrive over MCP but are not offered as a tool" do
      session = idle_session()

      line =
        Jason.encode!(%{
          jsonrpc: "2.0",
          id: 1,
          method: "joseph/signal",
          params: %{event: "turn_started"}
        })

      assert %{"result" => %{}} =
               line |> Protocol.handle_line(session) |> IO.iodata_to_binary() |> Jason.decode!()

      assert status(session) == "running"
      refute Enum.any?(Tools.list(session), &(&1.name =~ "signal"))
    end
  end

  describe "stopping the agent" do
    test "cancelling stops it at once" do
      session = idle_session()
      id = session.id

      {:ok, _} = Sessions.cancel(id)
      assert_received {:harness, :stop, ^id, nil}
    end

    test "a completed session's agent stops when its last turn ends" do
      session = idle_session()
      id = session.id
      {:ok, _} = Sessions.set_status(id, "completed")
      refute_received {:harness, :stop, ^id, nil}

      :ok = Sessions.signal(id, "turn_ended")
      assert_received {:harness, :stop, ^id, nil}
    end
  end

  describe "restart" do
    # Kills the session's process, and waits until the one that takes its
    # place has recovered. The first must have finished recovering too: one
    # killed while it reads the database takes the test's connection with it.
    defp restart(session) do
      pid = GenServer.whereis(Server.via(session.id))
      :sys.get_state(pid)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      :sys.get_state(restarted(session.id, pid))
    end

    defp restarted(id, old, tries \\ 250) do
      case GenServer.whereis(Server.via(id)) do
        pid when is_pid(pid) and pid != old ->
          pid

        _ when tries > 0 ->
          Process.sleep(20)
          restarted(id, old, tries - 1)
      end
    end

    test "a session whose agent went away while working is resumed with the input that waits" do
      session = harness_session()
      id = session.id
      {:ok, _} = Sessions.send_input(id, %{body: "the brief", sender: "user"})
      {:ok, _} = Sessions.start(id)
      {:ok, _} = Sessions.send_input(id, %{body: "next", sender: "user"})

      Fake.exited(true)
      restart(session)

      # The restarted process notices, and resumes the agent with the next input.
      assert_receive {:harness, :resume, ^id, "next"}, 1_000
      # The message comes from inside the resume, before the session saves
      # its status. A call is answered after that.
      :sys.get_state(GenServer.whereis(Server.via(id)))
      assert status(session) == "running"
    end

    test "a task interrupted in the middle of a turn waits, and tells its parent once" do
      parent = running_session(%{kind: "coordinator", name: "coordinator"})
      session = create_session(%{harness: "claude-code", parent_id: parent.id})
      {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
      {:ok, %Session{status: "running"}} = Sessions.start(session.id)

      Fake.exited(true)
      restart(session)

      assert status(session) == "idle"
      refute "harness_error" in types(session)
      assert [%Input{body: body}] = Sessions.list_inputs(parent.id)

      assert %{"type" => "task_interrupted", "payload" => %{"message" => message}} =
               Jason.decode!(body)

      assert message =~ "interrupted"
      assert message =~ "until it gets a message"

      # Another restart has nothing new to tell.
      restart(session)
      Joseph.Tasks.Endings.check()
      assert status(session) == "idle"
      assert [%Input{}] = Sessions.list_inputs(parent.id)

      # Its next message resumes the agent with its context.
      id = session.id
      {:ok, _} = Sessions.send_input(id, %{body: "carry on", sender: "user"})
      assert_receive {:harness, :resume, ^id, "carry on"}
      assert status(session) == "running"
    end

    test "a progress reminder does not wake a task that was interrupted" do
      parent = running_session(%{kind: "coordinator", name: "coordinator"})
      session = create_session(%{harness: "claude-code", parent_id: parent.id})
      id = session.id
      {:ok, _} = Sessions.send_input(id, %{body: "the brief", sender: "user"})
      {:ok, %Session{status: "running"}} = Sessions.start(id)

      {:ok, _} =
        Sessions.send_input(id, %{
          body: "write a note",
          sender: "server",
          idempotency_key: "progress_reminder:1"
        })

      Fake.exited(true)
      restart(session)

      assert status(session) == "idle"
      refute_received {:harness, :resume, ^id, _}
      assert [%Input{body: body}] = Sessions.list_inputs(parent.id)
      assert body =~ "task_interrupted"
    end

    test "a task is not failed when nobody can say whether its agent is there" do
      session = harness_session()
      {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
      {:ok, %Session{status: "running"}} = Sessions.start(session.id)

      Fake.exited(:unknown)
      restart(session)
      assert status(session) == "running"
    end

    test "Joseph's own session waits for the next message" do
      joseph =
        create_session(%{kind: "coordinator", name: "coordinator", harness: "claude-code"})

      {:ok, _} = Sessions.send_input(joseph.id, %{body: "hello", sender: "user"})
      {:ok, %Session{status: "starting"}} = Sessions.start(joseph.id)
      :ok = Sessions.signal(joseph.id, "ready")
      assert status(joseph) == "running"

      Fake.exited(true)
      restart(joseph)
      assert status(joseph) == "idle"
    end
  end

  describe "a terminal that does not answer in time" do
    defp recheck(session) do
      Kernel.send(GenServer.whereis(Server.via(session.id)), :check_agent)
      # A call is answered after the message above has been handled.
      Sessions.pending_permissions(session.id)
    end

    defp held(session) do
      for %{type: "input_held", payload: payload} <- Sessions.list_events(session.id),
          do: payload["reason"]
    end

    test "keeps a message queued, and gives it to the agent once the terminal answers" do
      session = idle_session()
      id = session.id
      Fake.times_out([:send])

      log =
        capture_log(fn ->
          assert {:ok, _} = Sessions.send_input(id, %{body: "hello", sender: "user"})
          recheck(session)
        end)

      assert log =~ "did not answer in time"
      refute log =~ "hello"
      assert status(session) == "idle"
      assert held(session) == ["terminal_timeout"]
      assert [%Input{state: "queued"}] = Sessions.list_inputs(id)

      Fake.times_out([])
      recheck(session)
      assert status(session) == "running"
      assert [%Input{state: "delivered"}] = Sessions.list_inputs(id)
    end

    test "is not typed into while it cannot even say whether the agent is there" do
      session = idle_session()
      id = session.id
      Fake.exited(:unknown)

      capture_log(fn ->
        assert {:ok, _} = Sessions.send_input(id, %{body: "hello", sender: "user"})
      end)

      refute_received {:harness, :send, ^id, _}
      assert status(session) == "idle"

      Fake.exited(false)
      recheck(session)
      assert_received {:harness, :send, ^id, "hello"}
    end

    test "keeps a message typed into a turn, and one an agent is resumed with" do
      session = idle_session()
      id = session.id
      Fake.mid_turn(true)
      {:ok, _} = Sessions.send_input(id, %{body: "the brief", sender: "user"})

      Fake.times_out([:interject, :resume])

      capture_log(fn ->
        {:ok, _} = Sessions.send_input(id, %{body: "one more thing", sender: "user"})
        assert status(session) == "running"

        Fake.exited(true)
        Fake.mid_turn(false)
        :ok = Sessions.signal(id, "turn_ended")
        assert_received {:harness, :resume, ^id, "one more thing"}
      end)

      assert status(session) == "idle"

      Fake.times_out([])
      recheck(session)
      assert status(session) == "running"
      assert Enum.all?(Sessions.list_inputs(id), &(&1.state == "delivered"))
    end

    test "has the agent started again, with its brief" do
      session = harness_session()
      id = session.id
      {:ok, _} = Sessions.send_input(id, %{body: "the brief", sender: "user"})
      Fake.times_out([:start])

      capture_log(fn -> assert {:ok, %Session{status: "starting"}} = Sessions.start(id) end)
      assert held(session) == ["terminal_timeout"]

      Fake.times_out([])
      recheck(session)
      assert_received {:harness, :start, ^id, "the brief"}
      assert_received {:harness, :start, ^id, "the brief"}
      assert status(session) == "running"

      recheck(session)
      refute_received {:harness, :start, ^id, _}
    end

    test "is not started again for a task cancelled in the meantime" do
      session = harness_session()
      id = session.id
      {:ok, _} = Sessions.send_input(id, %{body: "the brief", sender: "user"})
      Fake.times_out([:start])
      capture_log(fn -> {:ok, _} = Sessions.start(id) end)
      assert_received {:harness, :start, ^id, "the brief"}

      Fake.times_out([])
      {:ok, _} = Sessions.cancel(id)
      recheck(session)
      refute_received {:harness, :start, ^id, _}
    end
  end

  describe "an agent that has gone" do
    defp check_agent(session) do
      pid = GenServer.whereis(Server.via(session.id))
      Kernel.send(pid, :check_agent)
      # A call is answered after the message above has been handled.
      Sessions.pending_permissions(session.id)
    end

    test "in the middle of a turn fails the session and tells its parent" do
      parent = running_session(%{kind: "coordinator", name: "coordinator"})
      session = create_session(%{harness: "claude-code", parent_id: parent.id})
      {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
      {:ok, %Session{status: "running"}} = Sessions.start(session.id)

      check_agent(session)
      assert status(session) == "running"

      Fake.exited(true)
      check_agent(session)

      assert status(session) == "failed"
      assert "harness_error" in types(session)

      assert [%Input{body: body}] = Sessions.list_inputs(parent.id)
      assert body =~ "task_failed"
      assert body =~ "agent_exited"
    end

    # What `tmux kill-server` does, or running out of memory.
    for {name, since} <- [
          {"with the whole terminal server", :none},
          {"with a terminal server that has been replaced", {:ok, ~U[2100-01-01 00:00:00Z]}}
        ] do
      test "in the middle of a turn, #{name}, leaves the task idle and tells its parent once" do
        parent = running_session(%{kind: "coordinator", name: "coordinator"})
        session = create_session(%{harness: "claude-code", parent_id: parent.id})
        {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
        {:ok, %Session{status: "running"}} = Sessions.start(session.id)

        Fake.exited(true)
        Fake.terminal_since_is(unquote(Macro.escape(since)))
        check_agent(session)
        check_agent(session)

        assert status(session) == "idle"
        refute "harness_error" in types(session)
        assert [%Input{body: body}] = Sessions.list_inputs(parent.id)
        assert body =~ "task_interrupted"
      end
    end

    test "with the whole terminal server resumes the agent with the input that waits" do
      session = harness_session()
      id = session.id
      {:ok, _} = Sessions.send_input(id, %{body: "the brief", sender: "user"})
      {:ok, _} = Sessions.start(id)
      {:ok, _} = Sessions.send_input(id, %{body: "next", sender: "user"})

      Fake.exited(true)
      Fake.terminal_since_is(:none)
      check_agent(session)

      assert_received {:harness, :resume, ^id, "next"}
      assert status(session) == "running"
    end

    test "is found out at the next check when the terminal server gives no answer" do
      session = harness_session()
      {:ok, _} = Sessions.send_input(session.id, %{body: "the brief", sender: "user"})
      {:ok, _} = Sessions.start(session.id)

      Fake.exited(true)
      Fake.terminal_since_is({:error, :timeout})
      check_agent(session)
      assert status(session) == "running"

      Fake.terminal_since_is(:none)
      check_agent(session)
      assert status(session) == "idle"
    end

    test "with the whole terminal server leaves Joseph's own session to the next message" do
      joseph =
        create_session(%{kind: "coordinator", name: "coordinator", harness: "claude-code"})

      id = joseph.id
      {:ok, _} = Sessions.send_input(id, %{body: "hello", sender: "user"})
      {:ok, %Session{status: "starting"}} = Sessions.start(id)
      :ok = Sessions.signal(id, "ready")
      assert status(joseph) == "running"

      Fake.exited(true)
      Fake.terminal_since_is(:none)
      check_agent(joseph)
      assert status(joseph) == "idle"

      {:ok, _} = Sessions.send_input(id, %{body: "still there?", sender: "user"})
      assert_receive {:harness, :resume, ^id, "still there?"}
    end

    test "while a message is typed in mid-turn is told apart in the same way" do
      session = harness_session()
      id = session.id
      {:ok, _} = Sessions.send_input(id, %{body: "the brief", sender: "user"})
      {:ok, _} = Sessions.start(id)

      Fake.mid_turn(true)
      Fake.fail([:interject])
      Fake.exited(true)
      Fake.terminal_since_is(:none)
      {:ok, _} = Sessions.send_input(id, %{body: "one more thing", sender: "user"})

      assert_receive {:harness, :resume, ^id, "one more thing"}
      assert status(session) == "running"
    end

    test "while it waits for input is left for the next input to resume" do
      session = idle_session()
      Fake.exited(true)
      check_agent(session)

      assert status(session) == "idle"
    end
  end
end
