defmodule Joseph.MCP.Server do
  @moduledoc """
  Supervises the MCP listener and its connections. Takes `socket: path`,
  and does not start when the path is `nil`.
  """

  use Supervisor

  def start_link(opts) do
    if opts[:socket], do: Supervisor.start_link(__MODULE__, opts), else: :ignore
  end

  @impl true
  def init(opts) do
    connections = Joseph.MCP.ConnectionSupervisor

    children = [
      {DynamicSupervisor, name: connections, strategy: :one_for_one},
      {Joseph.MCP.Listener,
       socket: Keyword.fetch!(opts, :socket), connection_supervisor: connections}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
