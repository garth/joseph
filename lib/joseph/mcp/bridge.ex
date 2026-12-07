defmodule Joseph.MCP.Bridge do
  @moduledoc """
  The stdio side of `joseph mcp`: copies lines between an agent's standard
  input and output and the server's Unix socket.

  It reads the socket path from `JOSEPH_MCP_SOCKET` (falling back to the
  configured path) and the session token from `JOSEPH_MCP_TOKEN`. It holds
  no state and knows nothing about the protocol beyond sending the token
  first.
  """

  alias Joseph.MCP

  @doc """
  Runs until standard input ends or the server closes the connection.

  Options, for tests: `:socket`, `:token`, `:input` and `:output`.
  """
  def run(opts \\ []) do
    path = opts[:socket] || System.get_env("JOSEPH_MCP_SOCKET") || MCP.socket_path()
    token = opts[:token] || System.get_env("JOSEPH_MCP_TOKEN") || ""
    input = opts[:input] || :stdio
    output = opts[:output] || :stdio

    with {:path, path} when is_binary(path) <- {:path, path},
         {:ok, socket} <- :gen_tcp.connect({:local, path}, 0, [:binary, active: true]) do
      :ok = :gen_tcp.send(socket, [Jason.encode_to_iodata!(%{token: token}), ?\n])
      bridge = self()
      spawn_link(fn -> read_input(input, bridge) end)
      loop(socket, output)
    else
      {:path, _} -> {:error, :no_socket_configured}
      {:error, reason} -> {:error, {:connect_failed, path, reason}}
    end
  end

  defp loop(socket, output) do
    receive do
      {:input, line} ->
        :ok = :gen_tcp.send(socket, line)
        loop(socket, output)

      :input_closed ->
        # Close only the sending side, so replies still on their way arrive.
        :gen_tcp.shutdown(socket, :write)
        loop(socket, output)

      {:tcp, ^socket, data} ->
        IO.binwrite(output, data)
        loop(socket, output)

      {:tcp_closed, ^socket} ->
        :ok

      {:tcp_error, ^socket, reason} ->
        {:error, reason}
    end
  end

  defp read_input(input, bridge) do
    case IO.binread(input, :line) do
      line when is_binary(line) ->
        line = if String.ends_with?(line, "\n"), do: line, else: line <> "\n"
        send(bridge, {:input, line})
        read_input(input, bridge)

      _eof_or_error ->
        send(bridge, :input_closed)
    end
  end
end
