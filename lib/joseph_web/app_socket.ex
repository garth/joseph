defmodule JosephWeb.AppSocket do
  @moduledoc """
  The Android app's own websocket, `GET /app/socket`, which a service in
  the app keeps open in the background (`Joseph.Phone`). It is not for
  browsers: `JosephWeb.AppSocketController` refuses a request that names
  an origin, and no cookie is read.

  Messages are JSON objects in text frames, each with a `type`.

  The server speaks first:

      server -> app   {"type": "challenge", "nonce": "...", "v": 1}
      app -> server   {"type": "auth", "device": "<device id>",
                       "signature": "<Base64>", "app": "<version>"}
      server -> app   {"type": "ready", "ping": <seconds>}

  The signature is over `Joseph.Phone.signed/2`. Until it has passed, the
  only message taken is `auth`, once, within `@auth_timeout`. Anything
  else closes the connection.

  After `ready` the server sends a websocket ping every `ping` seconds.
  The phone's processor sleeps between them and an arriving packet wakes
  it, so the keep-alive is the server's, and the app runs no timer to stay
  connected. A connection that has sent nothing for `@idle_timeout` is
  dropped. Messages of a type this version does not know are ignored, so
  an older server and a newer app can still speak.

  What a close means is in its code:

    * 4001, refused: the device is unknown or logged out, it has no key,
      or the signature was not its key's. The app's key is no use any
      more, and the app forgets it.
    * 4002, replaced: the same app opened a newer connection.
    * 1013, try again later: the server could not read the key.
    * 1008: the app broke the protocol or took too long.

  A websocket is checked when it opens and then stays open, so the
  handler keeps checking, as the editor's does: it subscribes to the
  device's own topics before it checks the signature, closes at once
  when the device is revoked or its key changes, and looks both up again
  every `@recheck` ms in case a broadcast never arrived.
  """

  @behaviour WebSock

  require Logger

  alias Joseph.Phone

  @version 1
  @auth_timeout 10_000
  @ping 45_000
  @idle_timeout 120_000
  @recheck 30_000
  # Nothing the app sends is large.
  @max_frame 64 * 1024

  @refused 4001
  @replaced 4002

  @doc "Takes the app's upgrade. The caller has checked that it is no browser's."
  def upgrade(conn) do
    WebSockAdapter.upgrade(conn, __MODULE__, %{},
      timeout: setting(:idle_timeout, @idle_timeout),
      max_frame_size: @max_frame
    )
  end

  @impl true
  def init(_state) do
    nonce = Phone.challenge()
    timer = Process.send_after(self(), :auth_timeout, setting(:auth_timeout, @auth_timeout))

    {:push, text(%{type: "challenge", nonce: nonce, v: @version}),
     %{phase: :challenge, nonce: nonce, timer: timer, key: nil}}
  end

  @impl true
  def handle_in({data, opcode: :text}, %{phase: :challenge} = state) do
    case Jason.decode(data) do
      {:ok, %{"type" => "auth", "device" => device, "signature" => signature} = message}
      when is_binary(device) and is_binary(signature) ->
        authenticate(device, signature, message["app"], state)

      _ ->
        {:stop, :normal, {1008, "auth expected"}, state}
    end
  end

  def handle_in({_data, opcode: :text}, %{phase: :ready} = state) do
    # Nothing is asked of the app yet. A message of a kind this version
    # does not know is passed over.
    {:ok, state}
  end

  def handle_in(_frame, state), do: {:stop, :normal, {1008, "text expected"}, state}

  # Subscribed first and checked after, so that a logout or a change of
  # key between the check and the subscription is seen one way or the
  # other.
  defp authenticate(device, signature, app_version, state) do
    subscribed? =
      case Ecto.UUID.cast(device) do
        {:ok, id} ->
          :ok = JosephWeb.Endpoint.subscribe(Joseph.Auth.live_socket_id(id))
          :ok = Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(id))
          true

        :error ->
          false
      end

    case subscribed? && Phone.authenticate(device, state.nonce, signature) do
      {:ok, key} ->
        Process.cancel_timer(state.timer)
        Phone.connected(key, app_version)
        Logger.metadata(device_id: key.device_id)
        Process.send_after(self(), :ping, setting(:ping, @ping))
        Process.send_after(self(), :check, setting(:recheck, @recheck))

        {:push, text(%{type: "ready", ping: div(setting(:ping, @ping), 1000)}),
         %{state | phase: :ready, key: key, nonce: nil, timer: nil}}

      {:error, :unavailable} ->
        {:stop, :normal, {1013, "try again later"}, state}

      _ ->
        # Which of the reasons it was is not said, here or in the log.
        Logger.info("App socket: a connection was refused")
        {:stop, :normal, {@refused, "refused"}, state}
    end
  end

  @impl true
  def handle_control(_frame, state), do: {:ok, state}

  @impl true
  def handle_info(:auth_timeout, %{phase: :challenge} = state),
    do: {:stop, :normal, {1008, "no answer to the challenge"}, state}

  def handle_info(:ping, %{phase: :ready} = state) do
    Process.send_after(self(), :ping, setting(:ping, @ping))
    {:push, {:ping, ""}, state}
  end

  # The device was logged out.
  def handle_info(%Phoenix.Socket.Broadcast{event: "disconnect"}, state),
    do: {:stop, :normal, {@refused, "logged out"}, state}

  # The device's key was replaced or removed. A connection made with the
  # key that is there now stays.
  def handle_info({:phone, :key_changed}, %{phase: :ready} = state), do: check(state)

  def handle_info({:phone, :replaced, _by}, %{phase: :ready} = state),
    do: {:stop, :normal, {@replaced, "replaced"}, state}

  def handle_info(:check, %{phase: :ready} = state) do
    Process.send_after(self(), :check, setting(:recheck, @recheck))
    check(state)
  end

  def handle_info(_message, state), do: {:ok, state}

  defp check(state) do
    if Phone.current?(state.key),
      do: {:ok, state},
      else: {:stop, :normal, {@refused, "logged out"}, state}
  end

  @impl true
  def terminate(_reason, %{phase: :ready, key: key}) do
    Phone.disconnected(key.device_id)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp text(message), do: {:text, Jason.encode!(message)}

  defp setting(name, default), do: Application.get_env(:joseph, :phone, [])[name] || default
end
