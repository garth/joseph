defmodule Joseph.MCP.TasksSocketTest do
  # The socket a sandboxed task can reach: it serves that task's session
  # and nobody else.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP

  setup do
    stop_sessions_on_exit()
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

  defp connect(path, token) do
    {:ok, socket} =
      :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false, buffer: 999_999])

    :ok = :gen_tcp.send(socket, Jason.encode!(%{token: token}) <> "\n")
    socket
  end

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
end
