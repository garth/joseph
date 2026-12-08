defmodule Mix.Tasks.Joseph.Permission do
  @shortdoc "Runs `joseph permission` from a source checkout"

  @moduledoc """
  The development form of `joseph permission`. See `Joseph.CLI`.
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.shell(Mix.Shell.Quiet)
    Mix.Task.run("app.config")

    case Joseph.CLI.run(["permission" | args]) do
      0 -> :ok
      status -> exit({:shutdown, status})
    end
  end
end
