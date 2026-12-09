defmodule Joseph.Harness.Signal do
  @moduledoc """
  The client side of `joseph signal`: tells the server that the calling
  session's harness has reached a turn boundary.

  It is run by harness hooks, which inherit `JOSEPH_MCP_TOKEN` and
  `JOSEPH_MCP_SOCKET` from the agent's environment. The signal travels over
  the MCP socket as a `joseph/signal` request.
  """

  alias Joseph.MCP.Bridge

  # How long a request waits for a server that is stopped or restarting.
  # A hook that gave up at once lost its signal, and a turn that ended
  # during a restart then looked as if it never ended. It stays under the
  # time a harness allows a hook.
  @wait 30_000

  @doc """
  Sends `event` with optional `data` and waits for the server's answer.
  Takes the same `:socket` and `:token` options as the bridge.
  """
  def send_signal(event, data \\ nil, opts \\ []) do
    with {:ok, _result} <- request("joseph/signal", %{event: event, data: data}, opts), do: :ok
  end

  @doc """
  Sends one request over the MCP socket as the calling session and returns
  its result. It waits for as long as the server takes to answer, and for
  up to `:wait` milliseconds (default #{@wait}) for a server that cannot be
  reached.
  """
  def request(method, params, opts \\ []) do
    request = %{jsonrpc: "2.0", id: 1, method: method, params: params}
    {:ok, input} = StringIO.open(Jason.encode!(request) <> "\n")
    {:ok, output} = StringIO.open("")

    with :ok <-
           Bridge.run(
             [wait: @wait]
             |> Keyword.merge(opts)
             |> Keyword.merge(input: input, output: output)
           ) do
      {_, written} = StringIO.contents(output)

      case Jason.decode(written) do
        {:ok, %{"result" => result}} -> {:ok, result}
        {:ok, %{"error" => %{"message" => message}}} -> {:error, message}
        _ -> {:error, :no_answer}
      end
    end
  end
end
