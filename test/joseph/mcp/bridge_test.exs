defmodule Joseph.MCP.BridgeTest do
  # The bridge across a stop and a restart of the server. It runs as an
  # agent runs it: a process of its own, with pipes for its standard input
  # and output, which stays up while the server comes and goes.
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SessionHelpers

  alias Joseph.MCP
  alias Joseph.Sessions

  setup do
    stop_sessions_on_exit()
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    worker = running_session(%{parent_id: coordinator.id})
    socket = socket_path()
    %{worker: worker, socket: socket}
  end

  defp start_server(socket), do: start_supervised!({MCP.Server, socket: socket})

  # Stops the listener and every connection, and the session's process
  # with them, so that what comes back is rebuilt from the database as it
  # is after a restart of the whole server.
  defp stop_server(session) do
    :ok = stop_supervised(MCP.Server)

    case Registry.lookup(Joseph.Sessions.Registry, session.id) do
      [{pid, _}] -> DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)
      [] -> :ok
    end
  end

  defp start_bridge(socket, token, wait) do
    paths = Enum.flat_map([:joseph, :jason], &["-pa", Path.join(Application.app_dir(&1), "ebin")])

    code =
      "Joseph.MCP.Bridge.run(socket: System.fetch_env!(\"BRIDGE_SOCKET\"), " <>
        "token: System.fetch_env!(\"BRIDGE_TOKEN\"), " <>
        "wait: String.to_integer(System.fetch_env!(\"BRIDGE_WAIT\")))"

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        line: 1_000_000,
        args: paths ++ ["-e", code],
        env: [
          {~c"BRIDGE_SOCKET", to_charlist(socket)},
          {~c"BRIDGE_TOKEN", to_charlist(token)},
          {~c"BRIDGE_WAIT", Integer.to_charlist(wait)}
        ]
      ])

    on_exit(fn -> if Port.info(port), do: Port.close(port) end)
    port
  end

  defp write(port, message), do: Port.command(port, Jason.encode!(message) <> "\n")

  defp read(port, timeout \\ 10_000) do
    receive do
      {^port, {:data, {:eol, line}}} -> Jason.decode!(line)
      {^port, {:exit_status, status}} -> flunk("the bridge exited with status #{status}")
    after
      timeout -> flunk("nothing from the bridge in #{timeout} ms")
    end
  end

  defp progress(id, message) do
    %{
      jsonrpc: "2.0",
      id: id,
      method: "tools/call",
      params: %{name: "report_progress", arguments: %{message: message}}
    }
  end

  defp progress_notes(session) do
    for %{type: "progress", payload: payload} <- Sessions.list_events(session.id),
        do: payload["message"]
  end

  defp event_types(session), do: Enum.map(Sessions.list_events(session.id), & &1.type)

  test "a bridge that was open before a restart calls a tool for the same session after it",
       %{worker: worker, socket: socket} do
    start_server(socket)
    bridge = start_bridge(socket, MCP.token(worker.id), 30_000)

    write(bridge, %{jsonrpc: "2.0", id: 1, method: "initialize", params: %{}})
    assert %{"id" => 1, "result" => %{"capabilities" => capabilities}} = read(bridge)
    assert capabilities == %{"tools" => %{"listChanged" => true}}

    write(bridge, progress(2, "before"))
    assert %{"id" => 2, "result" => %{"isError" => false}} = read(bridge)

    stop_server(worker)
    refute File.exists?(socket)
    start_server(socket)

    # The server may be another version now, so the agent is told to read
    # the list of tools again.
    assert read(bridge) == %{"jsonrpc" => "2.0", "method" => "notifications/tools/list_changed"}

    write(bridge, progress(3, "after"))
    assert %{"id" => 3, "result" => %{"isError" => false}} = read(bridge)

    write(bridge, %{jsonrpc: "2.0", id: 4, method: "tools/list"})
    assert %{"id" => 4, "result" => %{"tools" => [_ | _]}} = read(bridge)

    assert progress_notes(worker) == ["before", "after"]
    assert "bridge_reconnected" in event_types(worker)
    assert Sessions.get_session(worker.id).status == "running"
  end

  test "a call made while the server is down waits and is made when it comes back",
       %{worker: worker, socket: socket} do
    start_server(socket)
    bridge = start_bridge(socket, MCP.token(worker.id), 30_000)

    write(bridge, progress(1, "before"))
    assert %{"id" => 1} = read(bridge)

    stop_server(worker)
    write(bridge, progress(2, "while down"))
    # Long enough for the bridge to have found the socket gone and tried again.
    Process.sleep(500)
    assert progress_notes(worker) == ["before"]
    start_server(socket)

    assert %{"method" => "notifications/tools/list_changed"} = read(bridge)
    assert %{"id" => 2, "result" => %{"isError" => false}} = read(bridge)
    assert progress_notes(worker) == ["before", "while down"]
  end

  test "a call made while the server stays down gets an error the agent can read, and the bridge lives on",
       %{worker: worker, socket: socket} do
    start_server(socket)
    bridge = start_bridge(socket, MCP.token(worker.id), 300)

    write(bridge, progress(1, "before"))
    assert %{"id" => 1} = read(bridge)

    stop_server(worker)
    write(bridge, progress(2, "while down"))

    assert %{"id" => 2, "result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             read(bridge)

    assert text =~ "cannot be reached"
    assert text =~ "was not made"

    # Anything that is not a tool call gets a JSON-RPC error.
    write(bridge, %{jsonrpc: "2.0", id: 3, method: "joseph/signal", params: %{event: "ready"}})
    assert %{"id" => 3, "error" => %{"code" => -32_003}} = read(bridge)

    start_server(socket)
    assert %{"method" => "notifications/tools/list_changed"} = read(bridge)

    write(bridge, progress(4, "after"))
    assert %{"id" => 4, "result" => %{"isError" => false}} = read(bridge)

    # The call that was refused was never made.
    assert progress_notes(worker) == ["before", "after"]
  end

  test "a bridge started while the server is down connects when it is there",
       %{worker: worker, socket: socket} do
    bridge = start_bridge(socket, MCP.token(worker.id), 30_000)
    write(bridge, %{jsonrpc: "2.0", id: 1, method: "tools/list"})
    Process.sleep(300)
    start_server(socket)

    # A first connection is no reconnection, so nothing is said about the tools.
    assert %{"id" => 1, "result" => %{"tools" => [_ | _]}} = read(bridge)
    refute "bridge_reconnected" in event_types(worker)
  end

  describe "a connection lost with a call unanswered" do
    # A server that the test plays itself, so that it can take a request
    # and go without answering it.
    setup %{socket: socket} do
      {:ok, listen} =
        :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, packet: :line, active: false])

      on_exit(fn ->
        :gen_tcp.close(listen)
        File.rm(socket)
      end)

      %{listen: listen}
    end

    defp accept(listen) do
      {:ok, connection} = :gen_tcp.accept(listen, 10_000)
      connection
    end

    defp line(connection) do
      {:ok, line} = :gen_tcp.recv(connection, 0, 10_000)
      Jason.decode!(line)
    end

    test "the agent is told the outcome is unknown, and the call is not made again",
         %{socket: socket, listen: listen} do
      bridge = start_bridge(socket, "a-token", 30_000)

      first = accept(listen)
      assert line(first) == %{"token" => "a-token"}

      write(bridge, progress(1, "cut off"))
      assert %{"id" => 1} = line(first)
      :gen_tcp.close(first)

      assert %{"id" => 1, "result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               read(bridge)

      assert text =~ "not known whether the call took effect"

      # The bridge comes back and says that it is a reconnection.
      second = accept(listen)
      assert line(second) == %{"token" => "a-token", "reconnect" => true}
      assert %{"method" => "notifications/tools/list_changed"} = read(bridge)

      write(bridge, %{jsonrpc: "2.0", id: 2, method: "ping"})
      # The next thing to arrive is the ping, not the call that was cut off.
      assert %{"id" => 2, "method" => "ping"} = line(second)
      :ok = :gen_tcp.send(second, ~s({"jsonrpc":"2.0","id":2,"result":{}}\n))
      assert %{"id" => 2, "result" => %{}} = read(bridge)
    end

    test "a request that changes nothing is sent again", %{socket: socket, listen: listen} do
      bridge = start_bridge(socket, "a-token", 30_000)

      first = accept(listen)
      assert %{"token" => _} = line(first)

      write(bridge, %{jsonrpc: "2.0", id: 1, method: "tools/list"})
      assert %{"id" => 1, "method" => "tools/list"} = line(first)
      :gen_tcp.close(first)

      second = accept(listen)
      assert %{"reconnect" => true} = line(second)
      assert %{"id" => 1, "method" => "tools/list"} = line(second)

      :ok = :gen_tcp.send(second, ~s({"jsonrpc":"2.0","id":1,"result":{"tools":[]}}\n))
      assert %{"method" => "notifications/tools/list_changed"} = read(bridge)
      assert read(bridge) == %{"jsonrpc" => "2.0", "id" => 1, "result" => %{"tools" => []}}
    end

    test "the bridge ends when its input ends", %{socket: socket, listen: listen} do
      bridge = start_bridge(socket, "a-token", 30_000)
      first = accept(listen)
      assert %{"token" => _} = line(first)
      :gen_tcp.close(first)
      second = accept(listen)
      assert %{"reconnect" => true} = line(second)

      # Closing a port's pipes is the only way to end its input, and it
      # ends the output with it, so the exit is seen from the socket.
      Port.close(bridge)
      assert {:error, :closed} = :gen_tcp.recv(second, 0, 10_000)
    end
  end

  describe "requests from hooks" do
    test "a signal sent while the server is down arrives when it is back",
         %{worker: worker, socket: socket} do
      {:ok, _} = Sessions.set_status(worker.id, "idle")
      token = MCP.token(worker.id)

      signal =
        Task.async(fn ->
          Joseph.Harness.Signal.send_signal("turn_started", nil, socket: socket, token: token)
        end)

      Process.sleep(300)
      start_server(socket)

      assert Task.await(signal, 10_000) == :ok
      assert Sessions.get_session(worker.id).status == "running"
    end

    test "a signal is sent again when its token could not be checked",
         %{worker: worker, socket: socket} do
      {:ok, _} = Sessions.set_status(worker.id, "idle")
      token = MCP.token(worker.id)
      start_server(socket)

      log =
        capture_log(fn ->
          Repo.query!("ALTER TABLE sessions RENAME TO sessions_away")

          signal =
            Task.async(fn ->
              Joseph.Harness.Signal.send_signal("turn_started", nil, socket: socket, token: token)
            end)

          Process.sleep(600)
          Repo.query!("ALTER TABLE sessions_away RENAME TO sessions")
          assert Task.await(signal, 10_000) == :ok
        end)

      assert log =~ "could not be checked"
      assert Sessions.get_session(worker.id).status == "running"
    end

    test "a signal gives up when its token cannot be checked for long",
         %{worker: worker, socket: socket} do
      token = MCP.token(worker.id)
      start_server(socket)

      capture_log(fn ->
        Repo.query!("ALTER TABLE sessions RENAME TO sessions_away")
        opts = [socket: socket, token: token, recheck: 300]
        assert {:error, message} = Joseph.Harness.Signal.send_signal("turn_started", nil, opts)
        assert message =~ "could not check"
        Repo.query!("ALTER TABLE sessions_away RENAME TO sessions")
      end)

      assert Sessions.get_session(worker.id).status == "running"
    end

    test "a signal gives up when the server stays down", %{worker: worker, socket: socket} do
      assert {:error, message} =
               Joseph.Harness.Signal.send_signal("turn_started", nil,
                 socket: socket,
                 token: MCP.token(worker.id),
                 wait: 200
               )

      assert message =~ "cannot be reached"
    end
  end
end
