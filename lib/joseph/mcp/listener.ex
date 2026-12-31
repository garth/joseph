defmodule Joseph.MCP.Listener do
  @moduledoc """
  Listens on the MCP Unix socket and starts a `Joseph.MCP.Connection` for
  each bridge that connects.

  The socket file is readable and writable by its owner only.

  With `tasks: true` it is the tasks' socket (`Joseph.MCP.TasksSocket`):
  its folder is made sure of first, and its connections serve sandboxed
  sessions only. If it cannot be opened the listener says why in the log
  and does not start, and the server runs on without it: a failure here
  must not stop the main socket, and with no tasks' socket no task is
  started in the sandbox.
  """

  use GenServer

  require Logger

  alias Joseph.MCP.Connection
  alias Joseph.MCP.TasksSocket

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :socket)
    supervisor = Keyword.fetch!(opts, :connection_supervisor)
    tasks? = Keyword.get(opts, :tasks, false)
    Process.flag(:trap_exit, true)

    with :ok <- folder(path, tasks?),
         :ok <- clear_stale_socket(path),
         {:ok, listen} <- listen(path),
         :ok <- File.chmod(path, 0o600) do
      if tasks?, do: TasksSocket.offer(path)
      acceptor = spawn_link(fn -> accept(listen, supervisor, tasks?) end)
      {:ok, %{path: path, listen: listen, acceptor: acceptor, tasks: tasks?}}
    else
      {:error, reason} when tasks? ->
        # The folder may have been right when the application started
        # (`TasksSocket.ready/1`), and the socket offered then.
        TasksSocket.withdraw()
        Logger.error(TasksSocket.explain(path, reason))
        :ignore

      {:error, reason} ->
        {:stop, {:mcp_socket, path, reason}}
    end
  end

  defp folder(path, true), do: TasksSocket.prepare(path)
  defp folder(path, false), do: File.mkdir_p(Path.dirname(path))

  @impl true
  def handle_info({:EXIT, pid, reason}, %{acceptor: pid} = state) do
    {:stop, {:acceptor_exited, reason}, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.tasks, do: TasksSocket.withdraw()
    :gen_tcp.close(state.listen)
    File.rm(state.path)
  end

  # Unix socket paths have a short maximum length (about 100 bytes), and
  # Erlang raises instead of returning an error when a path is over it.
  defp listen(path) do
    :gen_tcp.listen(0, [
      :binary,
      ifaddr: {:local, path},
      packet: :raw,
      active: false,
      # Lets a reply still go out after the bridge has closed its side.
      exit_on_close: false
    ])
  rescue
    ArgumentError -> {:error, :socket_path_too_long}
  end

  # A socket file left behind by a server that has gone is removed. One that
  # still answers belongs to a running server and is left alone.
  defp clear_stale_socket(path) do
    case connect(path) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        {:error, :in_use}

      {:error, :socket_path_too_long} = error ->
        error

      {:error, _} ->
        case File.rm(path) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # The path is used here first, so a path that is too long for a socket
  # is found here, before `listen/1` gets to it. Erlang exits for one.
  defp connect(path) do
    :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 500)
  catch
    :exit, :badarg -> {:error, :socket_path_too_long}
  end

  defp accept(listen, supervisor, tasks?) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        child = if tasks?, do: {Connection, {:tasks, socket}}, else: {Connection, socket}

        with {:ok, pid} <- DynamicSupervisor.start_child(supervisor, child),
             :ok <- :gen_tcp.controlling_process(socket, pid) do
          Connection.activate(pid)
        else
          error ->
            Logger.warning("MCP connection not started: #{Joseph.Failure.name(error)}")
            :gen_tcp.close(socket)
        end

        accept(listen, supervisor, tasks?)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        exit(reason)
    end
  end
end
