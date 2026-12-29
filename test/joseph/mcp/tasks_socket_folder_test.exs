defmodule Joseph.MCP.TasksSocketFolderTest do
  # When a server has a tasks' socket, and what it asks of the folder the
  # socket is in, which is the folder a sandbox has mounted.
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SessionHelpers

  alias Joseph.MCP
  alias Joseph.MCP.TasksSocket

  setup do
    # A folder for the main socket, short enough for a socket's path.
    name = "joseph-#{System.pid()}-#{System.unique_integer([:positive])}"
    dir = Path.join(System.tmp_dir!(), name)
    dir = if byte_size(dir) > 80, do: Path.join("/tmp", name), else: dir
    File.mkdir_p!(dir)

    on_exit(fn ->
      TasksSocket.withdraw()
      Application.delete_env(:joseph, Joseph.Sandbox)
      Application.delete_env(:joseph, Joseph.MCP)
      File.rm_rf!(dir)
    end)

    socket = Path.join(dir, "mcp.sock")
    Application.put_env(:joseph, Joseph.MCP, socket: socket)
    %{dir: dir, socket: socket, folder: Path.join(dir, "tasks")}
  end

  defp sandbox, do: Application.put_env(:joseph, Joseph.Sandbox, command: "/somewhere/bwrap")

  defp mode(path), do: Bitwise.band(File.lstat!(path).mode, 0o777)

  # The server's children, by their ids.
  defp children(server) do
    for {id, pid, _type, _modules} <- Supervisor.which_children(server), into: %{}, do: {id, pid}
  end

  defp ping(socket) do
    {:ok, port} =
      :gen_tcp.connect({:local, socket}, 0, [:binary, packet: :line, active: false])

    line = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "ping"})
    :ok = :gen_tcp.send(port, ~s({"token":""}\n) <> line <> "\n")
    {:ok, answer} = :gen_tcp.recv(port, 0, 5_000)
    Jason.decode!(answer)
  end

  # A server whose tasks' socket was refused: it runs, on its main socket
  # alone, and says why in its log.
  defp refused(context, opts, why) do
    log =
      capture_log(fn ->
        server = start_supervised!({MCP.Server, [socket: context.socket] ++ opts})
        assert children(server)[:tasks_listener] == :undefined
      end)

    assert log =~ "[error]"
    assert log =~ "The tasks' socket"
    assert log =~ why
    assert log =~ "No task can run in the sandbox"
    assert %{"result" => %{}} = ping(context.socket)
    assert MCP.tasks_socket_path() == nil

    # A task that has to run in the sandbox is not started.
    session = create_session() |> Ecto.Changeset.change(sandbox: true) |> Repo.update!()
    assert Joseph.Sandbox.plan(session, %{}) == {:error, :no_socket}
  end

  describe "a server with no sandbox" do
    test "has its main socket and nothing else", %{dir: dir, socket: socket} do
      server = start_supervised!({MCP.Server, socket: socket})

      refute Map.has_key?(children(server), :tasks_listener)
      assert File.ls!(dir) == ["mcp.sock"]
      assert MCP.tasks_socket_path() == nil
      assert %{"result" => %{}} = ping(socket)
    end

    test "has none even when it is given a path for one", %{dir: dir, socket: socket} do
      tasks = Path.join([dir, "elsewhere", "mcp.sock"])
      server = start_supervised!({MCP.Server, socket: socket, tasks_socket: tasks})

      refute Map.has_key?(children(server), :tasks_listener)
      assert File.ls!(dir) == ["mcp.sock"]
      assert MCP.tasks_socket_path() == nil
    end
  end

  describe "a server with a sandbox" do
    setup do
      sandbox()
    end

    test "listens for tasks in a folder of its own beside the main socket", context do
      %{dir: dir, socket: socket, folder: folder} = context
      server = start_supervised!({MCP.Server, socket: socket})

      assert is_pid(children(server)[:tasks_listener])
      assert Enum.sort(File.ls!(dir)) == ["mcp.sock", "tasks"]
      assert File.lstat!(folder).type == :directory
      assert mode(folder) == 0o700
      assert File.ls!(folder) == ["mcp.sock"]
      assert mode(Path.join(folder, "mcp.sock")) == 0o600
      assert MCP.tasks_socket_path() == Path.join(folder, "mcp.sock")

      # Nobody is told of a socket that is no longer listened on.
      :ok = stop_supervised(MCP.Server)
      assert MCP.tasks_socket_path() == nil
    end

    test "closes a folder that others could open", %{socket: socket, folder: folder} do
      File.mkdir_p!(folder)
      File.chmod!(folder, 0o755)

      start_supervised!({MCP.Server, socket: socket})
      assert mode(folder) == 0o700
      assert MCP.tasks_socket_path() == Path.join(folder, "mcp.sock")
    end

    test "refuses a folder that is a link to another", %{dir: dir, folder: folder} = context do
      target = Path.join(dir, "target")
      File.mkdir_p!(target)
      File.chmod!(target, 0o755)
      File.ln_s!(target, folder)

      refused(context, [], "symbolic link")

      # What the link points to is left as it was.
      assert File.ls!(target) == []
      assert mode(target) == 0o755
      assert File.lstat!(folder).type == :symlink
    end

    test "refuses a link that points nowhere", %{dir: dir, folder: folder} = context do
      File.ln_s!(Path.join(dir, "nowhere"), folder)
      refused(context, [], "symbolic link")
      refute File.exists?(Path.join(dir, "nowhere"))
    end

    test "refuses a path with a file where the folder would be", %{folder: folder} = context do
      File.write!(folder, "")
      refused(context, [], "is not a folder")
    end

    test "refuses a path that is too long for a socket", %{dir: dir} = context do
      tasks = Path.join([dir, String.duplicate("a", 120), "mcp.sock"])
      refused(context, [tasks_socket: tasks], "too long")
    end

    test "listens again once the folder has been put right", context do
      %{dir: dir, socket: socket, folder: folder} = context
      File.ln_s!(dir, folder)
      refused(context, [], "symbolic link")
      :ok = stop_supervised(MCP.Server)

      File.rm!(folder)
      start_supervised!({MCP.Server, socket: socket})
      assert MCP.tasks_socket_path() == Path.join(folder, "mcp.sock")
    end
  end

  # The sessions' processes start beside the listener when the application
  # boots, so the folder is checked before either.
  describe "ready/1, before any server listens" do
    test "does nothing with no sandbox", %{dir: dir, socket: socket} do
      assert TasksSocket.ready(socket) == :ok
      assert File.ls!(dir) == []
      assert MCP.tasks_socket_path() == nil
    end

    test "does nothing with no main socket" do
      sandbox()
      assert TasksSocket.ready(nil) == :ok
      assert MCP.tasks_socket_path() == nil
    end

    test "closes the folder, and a sandbox may be given the socket", context do
      %{socket: socket, folder: folder} = context
      sandbox()
      File.mkdir_p!(folder)
      File.chmod!(folder, 0o755)

      assert TasksSocket.ready(socket) == :ok
      assert mode(folder) == 0o700
      assert MCP.tasks_socket_path() == Path.join(folder, "mcp.sock")
    end

    test "offers nothing in a folder that is a link, and leaves the log to the listener",
         %{dir: dir, socket: socket, folder: folder} do
      sandbox()
      File.ln_s!(dir, folder)

      assert capture_log(fn -> assert TasksSocket.ready(socket) == :ok end) == ""
      assert MCP.tasks_socket_path() == nil
      assert File.lstat!(folder).type == :symlink
    end

    test "is undone by a listener that then refuses the folder", context do
      %{dir: dir, socket: socket, folder: folder} = context
      sandbox()
      assert TasksSocket.ready(socket) == :ok
      assert MCP.tasks_socket_path() == Path.join(folder, "mcp.sock")

      File.rmdir!(folder)
      File.ln_s!(dir, folder)
      refused(context, [], "symbolic link")
    end
  end

  describe "prepare/1" do
    test "makes the folder, closed, and leaves one that is right alone", %{folder: folder} do
      path = Path.join(folder, "mcp.sock")
      assert TasksSocket.prepare(path) == :ok
      assert mode(folder) == 0o700
      assert TasksSocket.prepare(path) == :ok
      assert mode(folder) == 0o700
      assert File.ls!(folder) == []
    end

    test "says what is wrong with a folder it refuses", %{dir: dir, folder: folder} do
      path = Path.join(folder, "mcp.sock")

      File.ln_s!(dir, folder)
      assert TasksSocket.prepare(path) == {:error, :folder_is_a_link}
      File.rm!(folder)

      File.write!(folder, "")
      assert TasksSocket.prepare(path) == {:error, :not_a_folder}
    end

    test "explains each reason in words, without the term" do
      for reason <- [
            :folder_is_a_link,
            :not_a_folder,
            :not_the_owner,
            :open_folder,
            :socket_path_too_long,
            :in_use
          ] do
        text = TasksSocket.explain("/run/joseph/tasks/mcp.sock", reason)
        assert text =~ "/run/joseph/tasks/mcp.sock"
        refute text =~ inspect(reason)
      end

      assert TasksSocket.explain("/run/joseph/tasks/mcp.sock", :eacces) =~ ":eacces"
    end
  end
end
