defmodule Mix.Tasks.Joseph.Login do
  @shortdoc "Runs `joseph login` from a source checkout"

  @moduledoc """
  The development form of `joseph login`. See `Joseph.CLI`.
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.shell(Mix.Shell.Quiet)
    Mix.Task.run("app.config")

    case Joseph.CLI.run(["login" | args]) do
      0 -> :ok
      status -> exit({:shutdown, status})
    end
  end
end
