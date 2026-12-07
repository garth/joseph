defmodule Mix.Tasks.Joseph.Signal do
  @shortdoc "Sends a harness signal to a running Joseph server"

  @moduledoc """
  Tells the server that the calling session's harness has reached a turn
  boundary. This is the development form of `joseph signal`, run by harness
  hooks.

      mix joseph.signal turn_ended < /dev/null

  The events are `ready`, `turn_started`, `turn_ended` and `notification`.
  Standard input is read to its end; if it holds a JSON object, as it does
  when a hook runs the command, the object is sent along with the event.
  """

  use Mix.Task

  @impl true
  def run([event]) do
    Mix.shell(Mix.Shell.Quiet)
    Mix.Task.run("app.config")

    data =
      with input when is_binary(input) <- IO.read(:stdio, :eof),
           {:ok, %{} = data} <- Jason.decode(input) do
        data
      else
        _ -> nil
      end

    case Joseph.Harness.Signal.send_signal(event, data) do
      :ok ->
        :ok

      {:error, reason} ->
        IO.puts(:stderr, "joseph signal: #{inspect(reason)}")
        exit({:shutdown, 1})
    end
  end

  def run(_args) do
    IO.puts(:stderr, "usage: mix joseph.signal <event>")
    exit({:shutdown, 2})
  end
end
