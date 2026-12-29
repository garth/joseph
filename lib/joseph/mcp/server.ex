defmodule Joseph.MCP.Server do
  @moduledoc """
  Supervises the MCP listeners and their connections. Takes `socket: path`,
  and does not start when the path is `nil`.

  On a server that has a sandbox set up (`Joseph.Sandbox.command/0`) a
  second listener serves the tasks' socket (`Joseph.MCP.TasksSocket`),
  whose connections take sandboxed sessions only. It is beside the main
  socket, or at `tasks_socket: path`. A server with no sandbox has the
  one listener and nothing else, whatever it is given.
  """

  use Supervisor

  alias Joseph.MCP.TasksSocket

  def start_link(opts) do
    if opts[:socket], do: Supervisor.start_link(__MODULE__, opts), else: :ignore
  end

  @impl true
  def init(opts) do
    connections = Joseph.MCP.ConnectionSupervisor
    socket = Keyword.fetch!(opts, :socket)

    tasks =
      if Joseph.Sandbox.command() do
        path = opts[:tasks_socket] || TasksSocket.beside(socket)

        [
          Supervisor.child_spec(
            {Joseph.MCP.Listener, socket: path, connection_supervisor: connections, tasks: true},
            id: :tasks_listener
          )
        ]
      else
        []
      end

    children =
      [
        {DynamicSupervisor, name: connections, strategy: :one_for_one},
        {Joseph.MCP.Listener, socket: socket, connection_supervisor: connections}
      ] ++ tasks

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
