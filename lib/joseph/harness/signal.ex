defmodule Joseph.Harness.Signal do
  @moduledoc """
  The client side of `joseph signal`: tells the server that the calling
  session's harness has reached a turn boundary.

  It is run by harness hooks, which inherit `JOSEPH_MCP_TOKEN` and
  `JOSEPH_MCP_SOCKET` from the agent's environment. The signal travels over
  the MCP socket as a `joseph/signal` request.
  """

  alias Joseph.MCP.Bridge

  @doc """
  Sends `event` with optional `data` and waits for the server's answer.
  Takes the same `:socket` and `:token` options as the bridge.
  """
  def send_signal(event, data \\ nil, opts \\ []) do
    request = %{
      jsonrpc: "2.0",
      id: 1,
      method: "joseph/signal",
      params: %{event: event, data: data}
    }

    {:ok, input} = StringIO.open(Jason.encode!(request) <> "\n")
    {:ok, output} = StringIO.open("")

    with :ok <- Bridge.run(Keyword.merge(opts, input: input, output: output)) do
      {_, written} = StringIO.contents(output)

      case Jason.decode(written) do
        {:ok, %{"result" => _}} -> :ok
        {:ok, %{"error" => %{"message" => message}}} -> {:error, message}
        _ -> {:error, :no_answer}
      end
    end
  end
end
