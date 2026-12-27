defmodule Joseph.MCP.Connection do
  @moduledoc """
  One bridge connected to the MCP socket.

  The first line the bridge sends is `{"token": "..."}`. Every line after
  that is a JSON-RPC message, answered in order.

  A bridge outlives the server and connects again when it comes back. It
  says so on the token line with `"reconnect": true`, and the session's
  log gets a `bridge_reconnected` event, which is how to tell afterwards
  that an agent got its tools back.

  The process traps exits, so when the server is stopped in the ordinary
  way a call it is in the middle of is finished and answered before the
  socket closes.

  A connection to the tasks' socket (`Joseph.MCP.tasks_socket_path/0`,
  started with `{:tasks, socket}`) serves a session that runs in the
  sandbox and nobody else: a caller with no token, and a session that is
  not sandboxed, are refused, whatever they ask.

  Its state and the messages it is sent hold the token and the text of
  requests, so nothing here may crash with them in hand: a request that
  fails is answered with an error (`Joseph.MCP.Protocol`), and
  `format_status/1` keeps them out of what OTP prints about the process.
  """

  use GenServer, restart: :temporary, shutdown: 2_000

  require Logger

  alias Joseph.Failure
  alias Joseph.MCP
  alias Joseph.MCP.Protocol
  alias Joseph.Sessions
  alias Joseph.Sessions.Session

  # A single message larger than this closes the connection.
  @max_line 8 * 1024 * 1024

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @impl true
  def init({:tasks, socket}) do
    Process.flag(:trap_exit, true)
    {:ok, %{socket: socket, buffer: "", phase: :token, caller: nil, tasks: true}}
  end

  def init(socket) do
    Process.flag(:trap_exit, true)
    {:ok, %{socket: socket, buffer: "", phase: :token, caller: nil, tasks: false}}
  end

  @doc "Called by the listener once it has handed the socket to this process."
  def activate(pid), do: GenServer.cast(pid, :activate)

  @impl true
  def handle_cast(:activate, state), do: listen(state)

  @impl true
  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    {lines, buffer} = split(state.buffer <> data)

    if byte_size(buffer) > @max_line do
      {:stop, :normal, state}
    else
      lines |> Enum.reduce(%{state | buffer: buffer}, &handle_line/2) |> listen()
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state), do: {:stop, :normal, state}
  def handle_info({:tcp_error, socket, _}, %{socket: socket} = state), do: {:stop, :normal, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: :gen_tcp.close(state.socket)

  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, %{phase: phase}} -> {:state, %{phase: phase}}
      {:message, _message} -> {:message, :withheld}
      {:log, _log} -> {:log, []}
      other -> other
    end)
  end

  # The bridge may have gone while its request was handled.
  defp listen(state) do
    case :inet.setopts(state.socket, active: :once) do
      :ok -> {:noreply, state}
      {:error, _reason} -> {:stop, :normal, state}
    end
  end

  defp handle_line("", state), do: state

  defp handle_line(line, %{phase: :token} = state),
    do: %{state | phase: :rpc, caller: check(line, state.tasks)}

  defp handle_line(line, %{caller: {:unchecked, hello}} = state) do
    caller = check(hello, state.tasks)
    Protocol.serve(line, with({:unchecked, _hello} <- caller, do: :unchecked), &reply(state, &1))
    %{state | caller: caller}
  end

  defp handle_line(line, state) do
    Protocol.serve(line, state.caller, &reply(state, &1))
    state
  end

  defp reply(state, answer), do: :gen_tcp.send(state.socket, answer)

  # A token that cannot be checked, such as while the database does not
  # answer, is checked again with each request, and a request that comes
  # before it could be is answered that nothing was done. Closing the
  # connection would leave a hook, which has sent its one request by then,
  # with no word of what became of it.
  defp check(hello, tasks?) do
    hello |> caller() |> admit(tasks?)
  catch
    kind, reason ->
      Logger.warning(
        "The token of an MCP connection could not be checked: " <>
          Failure.describe(kind, reason, __STACKTRACE__)
      )

      {:unchecked, hello}
  end

  # The tasks' socket is the one a sandboxed task can reach, so it takes
  # that task's session and nothing else. A session that has ended is
  # still told so.
  defp admit(caller, false), do: caller
  defp admit(%Session{sandbox: true} = session, true), do: session
  defp admit(:ended, true), do: :ended
  defp admit({:ended, _id} = ended, true), do: ended
  defp admit(_other, true), do: :refused

  defp caller(line) do
    case Jason.decode(line) do
      # `joseph login` and `joseph phone` have no session to act as.
      {:ok, %{"token" => ""}} ->
        nil

      {:ok, %{"token" => token} = hello} ->
        case MCP.authenticate(token) do
          {:ok, session} ->
            if hello["reconnect"] == true, do: note_reconnect(session)
            session

          {:error, {:ended, id}} ->
            {:ended, id}

          {:error, :ended} ->
            :ended

          {:error, :unauthorised} ->
            :refused
        end

      _ ->
        :refused
    end
  end

  # A session that is over keeps its log as it ended.
  defp note_reconnect(session) do
    unless Session.closed?(session) do
      Sessions.append_event(session.id, %{type: "bridge_reconnected", payload: %{}})
    end
  catch
    # The note is for the reader of the log. The bridge works without it.
    _kind, _reason -> :ok
  end

  defp split(data) do
    parts = String.split(data, "\n")
    {lines, [rest]} = Enum.split(parts, -1)
    {Enum.map(lines, &String.trim_trailing(&1, "\r")), rest}
  end
end
