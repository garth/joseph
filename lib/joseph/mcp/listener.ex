defmodule Joseph.MCP.Listener do
  @moduledoc """
  Listens on the MCP Unix socket and starts a `Joseph.MCP.Connection` for
  each bridge that connects.

  The socket file is readable and writable by its owner only.
  """

  use GenServer

  require Logger

  alias Joseph.MCP.Connection

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :socket)
    supervisor = Keyword.fetch!(opts, :connection_supervisor)
    Process.flag(:trap_exit, true)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- clear_stale_socket(path),
         {:ok, listen} <- listen(path),
         :ok <- File.chmod(path, 0o600) do
      acceptor = spawn_link(fn -> accept(listen, supervisor) end)
      {:ok, %{path: path, listen: listen, acceptor: acceptor}}
    else
      {:error, reason} -> {:stop, {:mcp_socket, path, reason}}
    end
  end

  @impl true
  def handle_info({:EXIT, pid, reason}, %{acceptor: pid} = state) do
    {:stop, {:acceptor_exited, reason}, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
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
    case :gen_tcp.connect({:local, path}, 0, [:binary, active: false], 500) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        {:error, :in_use}

      {:error, _} ->
        case File.rm(path) do
          :ok -> :ok
          {:error, :enoent} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp accept(listen, supervisor) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        with {:ok, pid} <- DynamicSupervisor.start_child(supervisor, {Connection, socket}),
             :ok <- :gen_tcp.controlling_process(socket, pid) do
          Connection.activate(pid)
        else
          error ->
            Logger.warning("MCP connection not started: #{Joseph.Failure.name(error)}")
            :gen_tcp.close(socket)
        end

        accept(listen, supervisor)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        exit(reason)
    end
  end
end
