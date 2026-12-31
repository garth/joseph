defmodule Joseph.MCP.TasksSocketTest do
  # The socket a sandboxed task can reach: it serves that task's session
  # and nobody else.
  use Joseph.DataCase

  import Joseph.SandboxHelpers, only: [bwrap: 0, usable?: 0]
  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()

    # A server has a tasks' socket only where a sandbox is set up. No
    # test here starts one, so the program need not be there.
    Application.put_env(:joseph, Joseph.Sandbox, command: "/somewhere/bwrap")
    on_exit(fn -> Application.delete_env(:joseph, Joseph.Sandbox) end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    plain = running_session(%{parent_id: coordinator.id})

    sandboxed =
      create_session(%{parent_id: coordinator.id})
      |> Ecto.Changeset.change(sandbox: true)
      |> Repo.update!()

    {:ok, _pid} = Joseph.Sessions.ensure_started(sandboxed.id)

    path = socket_path()

    tasks =
      Path.join([Path.dirname(path), "tasks-#{System.unique_integer([:positive])}", "mcp.sock"])

    on_exit(fn -> File.rm_rf!(Path.dirname(tasks)) end)
    start_supervised!({MCP.Server, socket: path, tasks_socket: tasks})

    %{coordinator: coordinator, plain: plain, sandboxed: sandboxed, path: path, tasks: tasks}
  end

  defp connect(path, token, hello \\ %{}) do
    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false, buffer: 999_999])

    :ok = :gen_tcp.send(socket, Jason.encode!(Map.put(hello, :token, token)) <> "\n")
    socket
  end

  # Ended this many seconds ago.
  defp ended(session, seconds) do
    at = DateTime.add(DateTime.utc_now(), -seconds)
    Repo.update_all(from(s in Session, where: s.id == ^session.id), set: [ended_at: at])
  end

  # What a caller could have changed: the session's row and its log.
  defp trace(session), do: {Sessions.get_session(session.id), Sessions.list_events(session.id)}

  defp request(socket, method, params \\ %{}) do
    line = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    :ok = :gen_tcp.send(socket, line <> "\n")
    {:ok, answer} = :gen_tcp.recv(socket, 0, 10_000)
    Jason.decode!(answer)
  end

  defp tools(socket) do
    %{"result" => %{"tools" => tools}} = request(socket, "tools/list")
    Enum.map(tools, & &1["name"])
  end

  test "is in a folder of its own that only the owner can open", %{tasks: tasks, path: path} do
    folder = Path.dirname(tasks)
    assert Bitwise.band(File.stat!(folder).mode, 0o777) == 0o700
    assert File.ls!(folder) == ["mcp.sock"]
    refute Path.dirname(path) == folder
  end

  test "serves the session of a sandboxed task", %{tasks: tasks, sandboxed: sandboxed} do
    socket = connect(tasks, MCP.token(sandboxed.id))
    assert "report_progress" in tools(socket)
    assert "complete_task" in tools(socket)

    assert %{"result" => %{"isError" => false}} =
             request(socket, "tools/call", %{
               name: "report_progress",
               arguments: %{message: "from the inside"}
             })

    assert Enum.any?(Joseph.Sessions.list_events(sandboxed.id), &(&1.type == "progress"))
  end

  test "gives a caller with no token nothing, a login link least of all", %{
    tasks: tasks,
    path: path
  } do
    socket = connect(tasks, "")

    for method <- ["joseph/login", "joseph/phone_adb", "tools/list"] do
      assert %{"error" => %{"message" => "Not authorised." <> _}} = request(socket, method)
    end

    assert Repo.aggregate(Joseph.Auth.LoginLink, :count) == 0

    # The main socket takes such a caller for the server's own user.
    assert %{"result" => %{"url" => _}} = request(connect(path, ""), "joseph/login")
  end

  test "refuses a session that does not run in the sandbox, Joseph's included", context do
    for session <- [context.plain, context.coordinator] do
      socket = connect(context.tasks, MCP.token(session.id))
      assert %{"error" => %{"message" => "Not authorised." <> _}} = request(socket, "tools/list")

      assert %{"error" => _} =
               request(socket, "tools/call", %{
                 name: "report_progress",
                 arguments: %{message: "x"}
               })

      # The same token works on the main socket.
      assert "report_progress" in tools(connect(context.path, MCP.token(session.id))) or
               session.kind == "coordinator"
    end
  end

  test "refuses a token that is not one", %{tasks: tasks} do
    socket = connect(tasks, "not-a-token")
    assert %{"error" => %{"message" => "Not authorised." <> _}} = request(socket, "tools/list")
  end

  # A bridge that connects again says so, and the session's log notes it.
  # That is for a session this socket serves, and no other.
  test "a session it refuses is left as it was, its log too", context do
    for session <- [context.plain, context.coordinator] do
      before = trace(session)

      socket = connect(context.tasks, MCP.token(session.id), %{reconnect: true})
      assert %{"error" => %{"message" => "Not authorised." <> _}} = request(socket, "tools/list")

      assert %{"error" => _} = request(socket, "joseph/signal", %{event: "turn_started"})
      assert trace(session) == before
    end

    # The session it serves has the note.
    sandboxed = context.sandboxed
    socket = connect(context.tasks, MCP.token(sandboxed.id), %{reconnect: true})
    assert "report_progress" in tools(socket)
    assert Enum.any?(Sessions.list_events(sandboxed.id), &(&1.type == "bridge_reconnected"))
  end

  describe "a session that has ended" do
    setup do
      Fake.observe()
    end

    test "is refused when it ran outside the sandbox", %{tasks: tasks, plain: plain, path: path} do
      {:ok, _} = Tasks.complete_task(plain, %{outcome: "done"})
      ended(plain, 3 * 60 * 60)
      token = MCP.token(plain.id)
      assert MCP.authenticate(token) == {:error, {:ended, plain.id}}
      before = trace(plain)

      socket = connect(tasks, token)

      for event <- ["turn_ended", "turn_failed", "notification"] do
        assert %{"error" => %{"message" => "Not authorised." <> _}} =
                 request(socket, "joseph/signal", %{event: event})
      end

      refute_received {:harness, :stop, _, _}
      assert trace(plain) == before

      # Its late hook is the main socket's to answer.
      assert %{"result" => %{}} =
               request(connect(path, token), "joseph/signal", %{event: "turn_ended"})
    end

    test "is refused when it ran outside the sandbox and is archived", context do
      %{tasks: tasks, plain: plain, coordinator: coordinator} = context
      {:ok, _} = Tasks.complete_task(plain, %{outcome: "done"})
      {:ok, _} = Tasks.archive_task(coordinator, plain.id)
      token = MCP.token(plain.id)
      assert MCP.authenticate(token) == {:error, :ended}

      assert %{"error" => %{"message" => "Not authorised." <> _}} =
               request(connect(tasks, token), "joseph/signal", %{event: "turn_ended"})
    end

    test "is refused when it is Joseph's own", %{tasks: tasks, coordinator: coordinator} do
      {:ok, _} = Sessions.cancel(coordinator.id)
      ended(coordinator, 3 * 60 * 60)
      token = MCP.token(coordinator.id)
      assert MCP.authenticate(token) == {:error, {:ended, coordinator.id}}
      before = trace(coordinator)

      socket = connect(tasks, token)

      assert %{"error" => %{"message" => "Not authorised." <> _}} =
               request(socket, "joseph/signal", %{event: "turn_ended"})

      refute_received {:harness, :stop, _, _}
      assert trace(coordinator) == before
    end

    # The last turn of a sandboxed task can end long after the task did,
    # and the hook that says so has this socket and no other.
    test "still has its late hook taken when it ran in the sandbox", context do
      %{tasks: tasks, coordinator: coordinator} = context

      worker = running_session(%{harness: "claude-code", parent_id: coordinator.id})
      id = worker.id
      Repo.update_all(from(s in Session, where: s.id == ^id), set: [sandbox: true])
      {:ok, _} = Tasks.complete_task(worker, %{outcome: "done"})
      ended(worker, 3 * 60 * 60)
      token = MCP.token(id)
      assert MCP.authenticate(token) == {:error, {:ended, id}}
      events = Sessions.list_events(id)

      socket = connect(tasks, token)
      assert %{"result" => %{}} = request(socket, "joseph/signal", %{event: "turn_ended"})
      assert_received {:harness, :stop, ^id, _}
      assert Sessions.list_events(id) == events

      # It is told that its token has stopped working, as on the main socket.
      assert %{"error" => %{"message" => "This session has ended" <> _}} =
               request(socket, "tools/list")
    end
  end

  # A sandbox has the folder mounted, so the server must keep the folder
  # and put the new socket in it, or a task that ran through a restart
  # could never report again.
  @tag skip: !usable?() && "bubblewrap cannot make a sandbox here"
  test "a sandbox that was running finds the socket again after a restart", context do
    %{tasks: tasks, path: path, sandboxed: sandboxed} = context
    folder = Path.dirname(tasks)

    # Each line it is sent, the program inside says whether the socket
    # is there.
    script = ~s(while read -r _; do if [ -S "$1" ]; then echo yes; else echo no; fi; done)

    system =
      Enum.flat_map(~w(/nix/store /bin /usr /lib /lib64), &["--ro-bind-try", &1, &1])

    args =
      ["--die-with-parent", "--unshare-user", "--unshare-pid"] ++
        system ++ ["--ro-bind", folder, folder, "--", "/bin/sh", "-c", script, "sh", tasks]

    port = Port.open({:spawn_executable, bwrap()}, [:binary, :exit_status, args: args])
    on_exit(fn -> if Port.info(port), do: Port.close(port) end)

    ask = fn ->
      Port.command(port, "?\n")
      assert_receive {^port, {:data, answer}}, 5_000
      String.trim(answer)
    end

    assert ask.() == "yes"

    :ok = stop_supervised(MCP.Server)
    assert ask.() == "no"

    start_supervised!({MCP.Server, socket: path, tasks_socket: tasks})
    assert ask.() == "yes"
    assert "report_progress" in tools(connect(tasks, MCP.token(sandboxed.id)))
  end
end
