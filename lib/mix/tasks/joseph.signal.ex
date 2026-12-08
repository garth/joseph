defmodule Mix.Tasks.Joseph.Signal do
  @shortdoc "Runs `joseph signal` from a source checkout"

  @moduledoc """
  The development form of `joseph signal`. See `Joseph.CLI`.
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.shell(Mix.Shell.Quiet)
    Mix.Task.run("app.config")

    case Joseph.CLI.run(["signal" | args]) do
      0 -> :ok
      status -> exit({:shutdown, status})
    end
  end
end
