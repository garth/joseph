defmodule Mix.Tasks.Joseph.Permission do
  @shortdoc "Asks a running Joseph server to decide a permission prompt"

  @moduledoc """
  Passes a harness's permission prompt to the server and prints the
  decision in the form a Claude Code `PermissionRequest` hook returns.
  This is the development form of `joseph permission`.

  Standard input is the hook's JSON input. The command waits until someone
  decides. When there is no decision it prints nothing and exits with
  status 1, which leaves the prompt to the harness.
  """

  use Mix.Task

  alias Joseph.Harness.Permission

  @impl true
  def run(_args) do
    # Standard output carries the decision, so Mix must not print to it.
    Mix.shell(Mix.Shell.Quiet)
    Mix.Task.run("app.config")

    with input when is_binary(input) <- IO.read(:stdio, :eof),
         {:ok, %{} = input} <- Jason.decode(input),
         {:ok, decision} <- Permission.request(input) do
      IO.puts(Jason.encode!(Permission.hook_output(decision)))
    else
      other ->
        IO.puts(:stderr, "joseph permission: #{inspect(other)}")
        exit({:shutdown, 1})
    end
  end
end
