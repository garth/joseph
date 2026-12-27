defmodule Joseph.MCP.Server do
  @moduledoc """
  Supervises the MCP listeners and their connections. Takes `socket: path`,
  and does not start when the path is `nil`.

  With `tasks_socket: path` a second listener serves the tasks' socket
  (`Joseph.MCP.tasks_socket_path/0`), whose connections take sandboxed
  sessions only.
  """

  use Supervisor

  def start_link(opts) do
    if opts[:socket], do: Supervisor.start_link(__MODULE__, opts), else: :ignore
  end

  @impl true
  def init(opts) do
    connections = Joseph.MCP.ConnectionSupervisor

    tasks =
      if path = opts[:tasks_socket] do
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
        {Joseph.MCP.Listener,
         socket: Keyword.fetch!(opts, :socket), connection_supervisor: connections}
      ] ++ tasks

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
