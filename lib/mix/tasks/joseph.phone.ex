defmodule Mix.Tasks.Joseph.Phone do
  @shortdoc "Runs `joseph phone` from a source checkout"

  @moduledoc """
  The development form of `joseph phone adb-address` and
  `joseph phone adb-connect`. See `Joseph.CLI`.
  """

  use Mix.Task

  @impl true
  def run(args) do
    Mix.shell(Mix.Shell.Quiet)
    Mix.Task.run("app.config")

    case Joseph.CLI.run(["phone" | args]) do
      0 -> :ok
      status -> exit({:shutdown, status})
    end
  end
end
