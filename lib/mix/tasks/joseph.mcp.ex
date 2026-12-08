defmodule Mix.Tasks.Joseph.Mcp do
  @shortdoc "Runs `joseph mcp` from a source checkout"

  @moduledoc """
  The development form of `joseph mcp`. See `Joseph.CLI`.
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.shell(Mix.Shell.Quiet)
    Mix.Task.run("app.config")

    case Joseph.CLI.run(["mcp" | args]) do
      0 -> :ok
      status -> exit({:shutdown, status})
    end
  end
end
