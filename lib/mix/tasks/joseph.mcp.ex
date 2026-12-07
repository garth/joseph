defmodule Mix.Tasks.Joseph.Mcp do
  @shortdoc "Runs the MCP stdio bridge to a running Joseph server"

  @moduledoc """
  Connects standard input and output to the MCP socket of a running Joseph
  server. This is the development form of `joseph mcp`.

      JOSEPH_MCP_TOKEN=... mix joseph.mcp

  `JOSEPH_MCP_SOCKET` overrides the socket path from the configuration. Get
  a token for a session with `Joseph.MCP.token(session_id)` in the server's
  shell.
  """

  use Mix.Task

  @impl true
  def run(_args) do
    # Standard output carries the protocol, so Mix must not print to it.
    Mix.shell(Mix.Shell.Quiet)
    Mix.Task.run("app.config")

    case Joseph.MCP.Bridge.run() do
      :ok ->
        :ok

      {:error, reason} ->
        IO.puts(:stderr, "joseph mcp: #{inspect(reason)}")
        exit({:shutdown, 1})
    end
  end
end
