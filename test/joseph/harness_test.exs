defmodule Joseph.HarnessTest do
  use Joseph.DataCase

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
    test "a session whose agent went away while working becomes idle" do
      session = harness_session()
      id = session.id
      {:ok, _} = Sessions.send_input(id, %{body: "the brief", sender: "user"})
      {:ok, _} = Sessions.start(id)
      {:ok, _} = Sessions.send_input(id, %{body: "next", sender: "user"})

      Fake.exited(true)
      pid = GenServer.whereis(Server.via(id))
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      # The restarted process notices, and resumes the agent with the next input.
      assert_receive {:harness, :resume, ^id, "next"}, 1_000
      assert status(session) == "running"
    end
  end
end
