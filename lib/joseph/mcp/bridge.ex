defmodule Joseph.MCP.Bridge do
  @moduledoc """
  The stdio side of `joseph mcp`: carries JSON-RPC lines between an agent's
  standard input and output and the server's Unix socket.

  It reads the socket path from `JOSEPH_MCP_SOCKET` (falling back to the
  configured path) and the session token from `JOSEPH_MCP_TOKEN`, and
  sends the token as the first line of every connection.

  ## Outliving the server

  The bridge lasts as long as the agent that started it, through any stop
  of the server. Claude Code does not start a stdio MCP server again once its
  process has exited in an interactive session, so a bridge that ended
  when the server stopped left its agent without Joseph's tools for the
  rest of the session. When the socket closes, or is not there to begin
  with, the bridge keeps running and tries again, waiting a little longer
  after each failure up to `@max_backoff`. The token and the socket path
  do not change across a restart, so the new connection is the same
  session.

  While there is no connection:

    * A request from the agent waits for one, for up to `:wait`
      milliseconds. After that it is answered here with an error that says
      the call was not made. A `tools/call` gets it as a tool result with
      `isError`, which is what the agent reads.
    * A request that was sent and not yet answered when the connection
      went is answered with an error that says nobody knows whether it
      took effect. `initialize`, `tools/list` and `ping` change nothing,
      so they are sent again on the next connection instead.
    * A notification from the agent is dropped. The server does nothing
      with them.

  After a connection that is not the first, the bridge tells the server so
  on the token line (`"reconnect": true`), which the server records in the
  session's log, and sends the agent `notifications/tools/list_changed`,
  because the server that came back may be a version with other tools.

  The bridge ends when its input ends and every request has its answer.

  ## Bytes

  The lines are copied as bytes. Erlang opens standard input and output
  as Unicode text, and a read for bytes from such a device fails on the
  first character outside Latin-1, which ended the bridge and with it
  the agent's connection to Joseph for the rest of its session. Bytes
  written to one are encoded a second time. So the bridge first sets the
  device to `latin1`, which passes every byte through as it is.
  """

  alias Joseph.MCP

  @default_wait 60_000
  @first_backoff 100
  @max_backoff 2_000
  @connect_timeout 1_000

  # Requests that change nothing, so they can be sent a second time.
  @repeatable ~w(initialize tools/list ping)

  # JSON-RPC error code for a request the bridge answers itself.
  @unavailable -32_003

  @not_made "The Joseph server cannot be reached: it is stopped or restarting. " <>
              "This call was not made and nothing has changed. The connection is " <>
              "tried again by itself, so wait a minute and make the same call again."

  @unknown "The connection to the Joseph server was lost before this call was answered, " <>
             "because the server stopped or restarted. It is not known whether the call " <>
             "took effect. Check before you repeat it, for example by reading the state " <>
             "it would have changed. A call that takes an idempotency_key is safe to " <>
             "repeat with the same key."

  @doc """
  Runs until standard input ends and every request has been answered.

  Options: `:socket`, `:token`, `:input` and `:output`, for tests, and
  `:wait`, the longest a request waits for a connection, in milliseconds
  (default #{@default_wait}).
  """
  def run(opts \\ []) do
    path = opts[:socket] || System.get_env("JOSEPH_MCP_SOCKET") || MCP.socket_path()
    input = opts[:input] || :stdio
    output = opts[:output] || :stdio

    if :stdio in [input, output], do: :io.setopts(:standard_io, encoding: :latin1)

    if is_binary(path) do
      bridge = self()
      spawn_link(fn -> read_input(input, bridge) end)
      send(bridge, :connect)

      loop(%{
        path: path,
        token: opts[:token] || System.get_env("JOSEPH_MCP_TOKEN") || "",
        output: output,
        wait: opts[:wait] || @default_wait,
        socket: nil,
        connected_before?: false,
        failures: 0,
        buffer: "",
        # Requests waiting for a connection, oldest first.
        waiting: [],
        # Requests sent and not yet answered, by ID.
        sent: %{},
        eof?: false
      })
    else
      {:error, :no_socket_configured}
    end
  end

  defp loop(%{eof?: true, waiting: [], sent: sent} = state) when sent == %{} do
    if state.socket, do: :gen_tcp.close(state.socket)
    :ok
  end

  defp loop(%{socket: socket} = state) do
    receive do
      {:input, line} ->
        state |> from_agent(line) |> loop()

      :input_closed ->
        loop(%{state | eof?: true})

      :connect when socket == nil ->
        state |> connect() |> loop()

      {:expire, ref} ->
        state |> expire(ref) |> loop()

      {:tcp, ^socket, data} ->
        state |> from_server(data) |> loop()

      {:tcp_closed, ^socket} ->
        state |> disconnected() |> loop()

      {:tcp_error, ^socket, _reason} ->
        :gen_tcp.close(socket)
        state |> disconnected() |> loop()

      # From a socket that has already been given up, or a second `:connect`.
      _other ->
        loop(state)
    end
  end

  ## From the agent

  defp from_agent(state, line) do
    case request(line) do
      nil when state.socket == nil -> state
      nil -> transmit(state, %{id: nil, line: line})
      request when state.socket == nil -> wait(state, request)
      request -> transmit(state, request)
    end
  end

  # What the bridge has to remember about a line from the agent: nothing
  # for a notification or a response, and the ID and kind of a request.
  defp request(line) do
    case Jason.decode(line) do
      {:ok, %{"id" => id, "method" => method} = message} when id != nil and is_binary(method) ->
        %{id: id, method: method, tool?: method == "tools/call" and is_map(message["params"])}
        |> Map.put(:line, line)

      _ ->
        nil
    end
  end

  defp wait(state, request) do
    ref = make_ref()
    Process.send_after(self(), {:expire, ref}, state.wait)
    %{state | waiting: state.waiting ++ [Map.put(request, :ref, ref)]}
  end

  defp expire(state, ref) do
    case Enum.split_with(state.waiting, &(&1.ref == ref)) do
      {[request], waiting} ->
        answer(state, request, @not_made)
        %{state | waiting: waiting}

      {[], _waiting} ->
        state
    end
  end

  defp transmit(state, request) do
    case :gen_tcp.send(state.socket, request.line) do
      :ok when request.id == nil ->
        state

      :ok ->
        %{state | sent: Map.put(state.sent, request.id, request)}

      # The socket has gone and its `tcp_closed` is on the way. This line
      # never left, so it waits for the next connection like any other.
      {:error, _reason} when request.id == nil ->
        state

      {:error, _reason} ->
        :gen_tcp.close(state.socket)
        state |> disconnected() |> wait(request)
    end
  end

  ## From the server

  defp from_server(state, data) do
    {lines, buffer} = split(state.buffer <> data)

    sent =
      Enum.reduce(lines, state.sent, fn line, sent ->
        write(state, [line, ?\n])
        answered(sent, line)
      end)

    %{state | buffer: buffer, sent: sent}
  end

  defp answered(sent, _line) when sent == %{}, do: sent

  defp answered(sent, line) do
    case Jason.decode(line) do
      {:ok, %{"id" => id} = message} when not is_map_key(message, "method") ->
        Map.delete(sent, id)

      _ ->
        sent
    end
  end

  defp split(data) do
    parts = :binary.split(data, "\n", [:global])
    {lines, [rest]} = Enum.split(parts, -1)
    {lines, rest}
  end

  ## The connection

  defp connect(state) do
    with {:ok, socket} <-
           :gen_tcp.connect({:local, state.path}, 0, [:binary, active: true], @connect_timeout),
         :ok <- :gen_tcp.send(socket, hello(state)) do
      if state.connected_before? do
        write(state, [
          Jason.encode_to_iodata!(%{jsonrpc: "2.0", method: "notifications/tools/list_changed"}),
          ?\n
        ])
      end

      waiting = state.waiting

      Enum.reduce(
        waiting,
        %{state | socket: socket, connected_before?: true, failures: 0, waiting: []},
        fn request, state ->
          # Still connected, unless an earlier line of these found the
          # socket gone, in which case the rest go on waiting as they were.
          if state.socket == socket,
            do: transmit(state, request),
            else: %{state | waiting: state.waiting ++ [request]}
        end
      )
    else
      {:error, _reason} -> retry_later(state)
    end
  end

  defp hello(state) do
    hello = if state.connected_before?, do: %{reconnect: true}, else: %{}
    [Jason.encode_to_iodata!(Map.put(hello, :token, state.token)), ?\n]
  end

  defp retry_later(state) do
    delay = min(@first_backoff * Integer.pow(2, min(state.failures, 10)), @max_backoff)
    Process.send_after(self(), :connect, delay)
    %{state | socket: nil, failures: state.failures + 1}
  end

  # The connection has gone. What was sent and not answered is either
  # sent again or answered here, and the bridge starts trying to connect.
  defp disconnected(state) do
    {again, lost} =
      state.sent
      |> Map.values()
      |> Enum.split_with(&(&1.method in @repeatable))

    Enum.each(lost, &answer(state, &1, @unknown))
    state = %{state | socket: nil, buffer: "", sent: %{}}
    send(self(), :connect)
    Enum.reduce(again, state, &wait(&2, &1))
  end

  defp answer(state, %{tool?: true} = request, text) do
    reply(state, request, %{result: %{content: [%{type: "text", text: text}], isError: true}})
  end

  defp answer(state, request, text) do
    reply(state, request, %{error: %{code: @unavailable, message: text}})
  end

  defp reply(state, request, body) do
    message = Map.merge(%{jsonrpc: "2.0", id: request.id}, body)
    write(state, [Jason.encode_to_iodata!(message), ?\n])
  end

  # Nobody is left to read once the agent has closed the other end, so the
  # bridge goes then instead of waiting out the requests it still holds.
  defp write(state, data) do
    IO.binwrite(state.output, data)
  rescue
    ErlangError -> exit(:normal)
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
