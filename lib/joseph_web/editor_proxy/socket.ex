defmodule JosephWeb.EditorProxy.Socket do
  @moduledoc """
  The websocket leg of `JosephWeb.EditorProxy`. `upgrade/3` is called
  only for a request the proxy has let through (login, origin and path),
  and takes the browser's upgrade. The handler then opens a websocket of
  its own to the editor's Unix socket and passes text and binary frames
  both ways. Pings are answered on each side and not passed on.

  A websocket is checked once, when it opens, and then stays open, so
  the handler also listens for the device being revoked
  (`Joseph.Auth.live_socket_id/1`, the topic that disconnects a device's
  LiveViews) and closes when it is: logging a browser out ends its
  editor's terminal too.

  The editor is asked for the same path and query the browser asked for,
  with the browser's headers less the session cookie and the websocket's
  own (`Sec-WebSocket-*`), so no extension or subprotocol is agreed with
  the editor on the browser's behalf.
  """

  @behaviour WebSock

  require Logger

  alias JosephWeb.EditorProxy.Upstream

  @handshake_timeout 10_000
  # The editor's client sends a keep-alive every few seconds.
  @idle_timeout 120_000
  # One frame can be a whole file being saved.
  @max_frame 128 * 1024 * 1024

  @doc "Takes the browser's upgrade for a request the proxy has checked, from `device`."
  def upgrade(conn, socket, cookie, device) do
    state = %{
      socket: socket,
      device: device.id,
      target: Upstream.target(conn),
      headers:
        conn
        |> Upstream.request_headers(cookie)
        |> Enum.reject(fn {name, _} -> String.starts_with?(name, "sec-websocket-") end)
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
    :ok = JosephWeb.Endpoint.subscribe(Joseph.Auth.live_socket_id(device))

    with {:ok, mint} <- Upstream.connect(socket),
         {:ok, mint, ref} <- Mint.WebSocket.upgrade(:ws, mint, target, headers),
         {:ok, mint, status, resp_headers, early} <- handshake(mint, ref, {nil, nil, []}),
         {:ok, mint, websocket} <- Mint.WebSocket.new(mint, ref, status, resp_headers),
         {:ok, mint} <- Mint.HTTP.set_mode(mint, :active) do
      incoming(%{mint: mint, ref: ref, websocket: websocket}, early)
    else
      error ->
        Logger.warning("Editor: the editor refused a websocket (#{reason(error)})")
        {:stop, :normal, {1011, "The editor is not answering"}, %{mint: mint_of(error)}}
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
    case send_frame(state, {opcode, data}) do
      {:ok, state} -> {:ok, state}
      {:error, state, _reason} -> {:stop, :normal, {1011, "The editor went away"}, state}
    end
  end

  @impl true
  def handle_control(_frame, state), do: {:ok, state}

  @impl true
  def handle_info(%Phoenix.Socket.Broadcast{event: "disconnect"}, state),
    do: {:stop, :normal, {1008, "This device has been logged out"}, state}

  def handle_info(message, state) do
    case Mint.WebSocket.stream(state.mint, message) do
      {:ok, mint, responses} ->
        data = for {:data, ref, data} <- responses, ref == state.ref, into: "", do: data
        incoming(%{state | mint: mint}, data)

      {:error, mint, _reason, _responses} ->
        {:stop, :normal, {1011, "The editor went away"}, %{state | mint: mint}}

      :unknown ->
        {:ok, state}
    end
  end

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
