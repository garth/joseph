defmodule JosephWeb.EditorProxy.Socket do
  @moduledoc """
  The websocket leg of `JosephWeb.EditorProxy`. `upgrade/4` is called
  only for a request the proxy has let through (login, origin and path),
  and takes the browser's upgrade. The handler then opens a websocket of
  its own to the editor's Unix socket and passes text and binary frames
  both ways. Pings are answered on each side and not passed on.

  A websocket is checked when it opens and then stays open, so the
  handler keeps checking:

    * it listens for the device being revoked
      (`Joseph.Auth.live_socket_id/1`, the topic that disconnects a
      device's LiveViews) and for the editor being restarted
      (`Joseph.Editor.Guard.subscribe/0`), and closes on either;
    * it subscribes to both before anything else and then looks the
      device up again, so a logout that came between the proxy's check
      and the subscription is not missed, and once more when the editor
      has answered the upgrade, before any frame is passed;
    * it looks the device up again every `@recheck` ms, in case a
      broadcast never arrived, and before it passes a frame either way
      when the last look is more than `@frame_recheck` ms old, so typing
      and a terminal's output cost one look a second at most. The same
      look finds a device that has gone unused for too long, and the one
      every `@recheck` ms notes that this one is in use
      (`Joseph.Auth.check_in/1`).

  Closing the websocket ends this connection and nothing else. The
  editor keeps a terminal running for a browser that comes back, which is
  why a logout also restarts the editor (`Joseph.Editor.Guard`).

  When the editor's side goes away, with a close frame or without one,
  the browser's side is closed too.

  The editor is asked for the same path and query the browser asked for,
  with the headers `JosephWeb.EditorProxy.Upstream.request_headers/1`
  passes. The websocket's own (`Sec-WebSocket-*`) are not among them, so
  no extension or subprotocol is agreed with the editor on the browser's
  behalf.
  """

  @behaviour WebSock

  require Logger

  alias JosephWeb.EditorProxy.Upstream

  @handshake_timeout 10_000
  # The editor's client sends a keep-alive every few seconds.
  @idle_timeout 120_000
  # One frame can be a whole file being saved.
  @max_frame 128 * 1024 * 1024
  # How often an open websocket's device is looked up again.
  @recheck 30_000
  # How old the last look may be when a frame is passed.
  @frame_recheck 1_000

  @doc "Takes the browser's upgrade for a request the proxy has checked, from `device`."
  def upgrade(conn, socket, device) do
    state = %{
      socket: socket,
      device: device.id,
      target: Upstream.target(conn),
      headers: Upstream.request_headers(conn)
    }

    WebSockAdapter.upgrade(conn, __MODULE__, state,
      timeout: @idle_timeout,
      max_frame_size: @max_frame
    )
  rescue
    # Not a websocket handshake after all: a POST, or one with no key.
    WebSockAdapter.UpgradeError ->
      JosephWeb.EditorProxy.refuse(conn, 400, "That is not a websocket request.")
  end

  @impl true
  def init(%{socket: socket, target: target, headers: headers, device: device}) do
    # Subscribed first and checked after, so that a logout or a restart
    # between the proxy's own checks and here is seen one way or the other.
    :ok = JosephWeb.Endpoint.subscribe(Joseph.Auth.live_socket_id(device))
    :ok = Joseph.Editor.Guard.subscribe()
    Joseph.Auth.check_in(device)

    if close = shut(device) do
      {:stop, :normal, close, %{mint: nil}}
    else
      Process.send_after(self(), :check_device, recheck())
      connect(socket, target, headers, device)
    end
  end

  # The close a websocket of `device` is to be given now, if any: the
  # device is logged out, or the editor is shut for a restart.
  defp shut(device) do
    cond do
      not Joseph.Auth.active_device?(device) -> {1008, "This device has been logged out"}
      Joseph.Editor.Guard.held?() -> {1012, "The editor is restarting"}
      true -> nil
    end
  end

  defp connect(socket, target, headers, device) do
    with {:ok, mint} <- Upstream.connect(socket),
         {:ok, mint, ref} <- Mint.WebSocket.upgrade(:ws, mint, target, headers),
         {:ok, mint, status, resp_headers, early} <- handshake(mint, ref, {nil, nil, []}),
         {:ok, mint, websocket} <- Mint.WebSocket.new(mint, ref, status, resp_headers),
         {:ok, mint} <- Mint.HTTP.set_mode(mint, :active) do
      state = %{mint: mint, ref: ref, websocket: websocket, device: device, looked: now()}

      # The editor can be slow to answer, and a logout or a restart in
      # that time is still a message waiting. So both are looked at again
      # before what came with the editor's answer is passed on, and the
      # age of the last look is counted from this one.
      if close = shut(device),
        do: {:stop, :normal, close, state},
        else: incoming(%{state | looked: now()}, early)
    else
      error ->
        Logger.warning("Editor: the editor refused a websocket (#{reason(error)})")
        {:stop, :normal, {1011, "The editor is not answering"}, %{mint: mint_of(error)}}
    end
  end

  defp recheck, do: Application.get_env(:joseph, :editor, [])[:recheck] || @recheck
  defp now, do: System.monotonic_time(:millisecond)

  # The state for a device that is still logged in, looked up again when
  # the last look is old, and `nil` for one that is not.
  defp logged_in(state) do
    old = Application.get_env(:joseph, :editor, [])[:frame_recheck] || @frame_recheck

    cond do
      now() - state.looked < old -> state
      Joseph.Auth.active_device?(state.device) -> %{state | looked: now()}
      true -> nil
    end
  end

  # Reads the editor's answer to the upgrade. Frames that arrived with it
  # are kept for `incoming/2`.
  defp handshake(mint, ref, {status, headers, data}) do
    case Mint.WebSocket.recv(mint, 0, @handshake_timeout) do
      {:ok, mint, responses} ->
        acc =
          Enum.reduce(responses, {status, headers, data, false}, fn
            {:status, ^ref, status}, {_, headers, data, done} ->
              {status, headers, data, done}

            {:headers, ^ref, headers}, {status, _, data, done} ->
              {status, headers, data, done}

            {:data, ^ref, more}, {status, headers, data, done} ->
              {status, headers, [data, more], done}

            {:done, ^ref}, {status, headers, data, _} ->
              {status, headers, data, true}

            _other, acc ->
              acc
          end)

        case acc do
          {status, headers, data, true} when headers != nil ->
            {:ok, mint, status, headers, IO.iodata_to_binary(data)}

          # With HTTP/1 the answer to an upgrade has no end of its own.
          {101, headers, data, _} when headers != nil ->
            {:ok, mint, 101, headers, IO.iodata_to_binary(data)}

          {status, headers, data, false} ->
            handshake(mint, ref, {status, headers, data})
        end

      {:error, mint, reason, _responses} ->
        {:error, mint, reason}
    end
  end

  @impl true
  def handle_in({data, opcode: opcode}, state) when opcode in [:text, :binary] do
    with %{} = state <- logged_in(state),
         {:ok, state} <- send_frame(state, {opcode, data}) do
      {:ok, state}
    else
      nil -> {:stop, :normal, {1008, "This device has been logged out"}, state}
      {:error, state, _reason} -> {:stop, :normal, {1011, "The editor went away"}, state}
    end
  end

  @impl true
  def handle_control(_frame, state), do: {:ok, state}

  @impl true
  def handle_info(%Phoenix.Socket.Broadcast{event: "disconnect"}, state),
    do: {:stop, :normal, {1008, "This device has been logged out"}, state}

  def handle_info({:editor, :restarting}, state),
    do: {:stop, :normal, {1012, "The editor is restarting"}, state}

  def handle_info(:check_device, state) do
    if Joseph.Auth.check_in(state.device) do
      Process.send_after(self(), :check_device, recheck())
      {:ok, state}
    else
      {:stop, :normal, {1008, "This device has been logged out"}, state}
    end
  end

  def handle_info(message, state) do
    case logged_in(state) do
      nil -> {:stop, :normal, {1008, "This device has been logged out"}, state}
      state -> from_editor(message, state)
    end
  end

  defp from_editor(message, state) do
    case Mint.WebSocket.stream(state.mint, message) do
      {:ok, mint, responses} ->
        data = for {:data, ref, data} <- responses, ref == state.ref, into: "", do: data
        state = %{state | mint: mint}

        # The editor closing its side with no close frame ends the
        # response (`:done`) or fails it (`:error`). Either way nothing
        # more can come, so what did come is passed on and the browser's
        # side is closed.
        if Enum.any?(responses, &ended?(&1, state.ref)),
          do: ended(incoming(state, data)),
          else: incoming(state, data)

      {:error, mint, _reason, _responses} ->
        {:stop, :normal, {1011, "The editor went away"}, %{state | mint: mint}}

      :unknown ->
        {:ok, state}
    end
  end

  defp ended?({:done, ref}, ref), do: true
  defp ended?({:error, ref, _reason}, ref), do: true
  defp ended?(_response, _ref), do: false

  defp ended({:ok, state}), do: {:stop, :normal, {1011, "The editor went away"}, state}

  defp ended({:push, frames, state}),
    do: {:stop, :normal, {1011, "The editor went away"}, frames, state}

  # The editor sent a close frame of its own before it went.
  defp ended(stop), do: stop

  @impl true
  def terminate(_reason, state) do
    with %{websocket: _} <- state, {:ok, state} <- send_frame(state, :close) do
      Mint.HTTP.close(state.mint)
    else
      {:error, %{mint: mint}, _reason} -> Mint.HTTP.close(mint)
      %{mint: mint} when mint != nil -> Mint.HTTP.close(mint)
      _ -> :ok
    end

    :ok
  end

  # Bytes from the editor: decoded and passed to the browser.
  defp incoming(state, ""), do: {:ok, state}

  defp incoming(state, data) do
    case Mint.WebSocket.decode(state.websocket, data) do
      {:ok, websocket, frames} ->
        deliver(%{state | websocket: websocket}, frames, [])

      {:error, websocket, _reason} ->
        {:stop, :normal, {1011, "The editor sent what could not be read"},
         %{state | websocket: websocket}}
    end
  end

  defp deliver(state, [], []), do: {:ok, state}
  defp deliver(state, [], out), do: {:push, Enum.reverse(out), state}

  defp deliver(state, [{kind, data} | rest], out) when kind in [:text, :binary],
    do: deliver(state, rest, [{kind, data} | out])

  defp deliver(state, [{:ping, data} | rest], out) do
    case send_frame(state, {:pong, data}) do
      {:ok, state} -> deliver(state, rest, out)
      {:error, state, _reason} -> {:stop, :normal, {1011, "The editor went away"}, state}
    end
  end

  defp deliver(state, [{:close, code, reason} | _rest], out),
    do: {:stop, :normal, {close_code(code), reason || ""}, Enum.reverse(out), state}

  defp deliver(state, [_other | rest], out), do: deliver(state, rest, out)

  # Codes a peer may not send are passed on as an ordinary close.
  defp close_code(code) when code in 1000..4999 and code not in [1004, 1005, 1006, 1015], do: code
  defp close_code(_code), do: 1000

  defp send_frame(state, frame) do
    with {:ok, websocket, data} <- Mint.WebSocket.encode(state.websocket, frame),
         state = %{state | websocket: websocket},
         {:ok, mint} <- Mint.WebSocket.stream_request_body(state.mint, state.ref, data) do
      {:ok, %{state | mint: mint}}
    else
      {:error, %Mint.WebSocket{} = websocket, reason} ->
        {:error, %{state | websocket: websocket}, reason}

      {:error, mint, reason} ->
        {:error, %{state | mint: mint}, reason}
    end
  end

  defp reason({:error, _mint, reason}), do: inspect(reason)
  defp reason({:error, reason}), do: inspect(reason)
  defp reason(other), do: inspect(other)

  defp mint_of({:error, mint, _reason}) when is_struct(mint), do: mint
  defp mint_of(_error), do: nil
end
