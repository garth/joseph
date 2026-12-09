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
  """

  use GenServer, restart: :temporary, shutdown: 2_000

  alias Joseph.MCP
  alias Joseph.MCP.Protocol
  alias Joseph.Sessions
  alias Joseph.Sessions.Session

  # A single message larger than this closes the connection.
  @max_line 8 * 1024 * 1024

  def start_link(socket), do: GenServer.start_link(__MODULE__, socket)

  @doc "Called by the listener once it has handed the socket to this process."
  def activate(pid), do: GenServer.cast(pid, :activate)

  @impl true
  def init(socket) do
    Process.flag(:trap_exit, true)
    {:ok, %{socket: socket, buffer: "", phase: :token, caller: nil}}
  end

  @impl true
  def handle_cast(:activate, state) do
    :ok = :inet.setopts(state.socket, active: :once)
    {:noreply, state}
  end

  @impl true
  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    {lines, buffer} = split(state.buffer <> data)

    if byte_size(buffer) > @max_line do
      {:stop, :normal, state}
    else
      state = Enum.reduce(lines, %{state | buffer: buffer}, &handle_line/2)
      :ok = :inet.setopts(socket, active: :once)
      {:noreply, state}
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state), do: {:stop, :normal, state}
  def handle_info({:tcp_error, socket, _}, %{socket: socket} = state), do: {:stop, :normal, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: :gen_tcp.close(state.socket)

  defp handle_line("", state), do: state

  defp handle_line(line, %{phase: :token} = state) do
    caller =
      with {:ok, %{"token" => token} = hello} <- Jason.decode(line),
           {:ok, session} <- MCP.authenticate(token) do
        if hello["reconnect"] == true, do: note_reconnect(session)
        session
      else
        _ -> nil
      end

    %{state | phase: :rpc, caller: caller}
  end

  defp handle_line(line, state) do
    case Protocol.handle_line(line, state.caller) do
      nil -> :ok
      reply -> :gen_tcp.send(state.socket, reply)
    end

    state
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
