defmodule JosephWeb.AppSocket do
  @moduledoc """
  The Android app's own websocket, `GET /app/socket`, which a service in
  the app keeps open in the background (`Joseph.Phone`). It is not for
  browsers: `JosephWeb.AppSocketController` refuses a request that names
  an origin, and no cookie is read.

  Messages are JSON objects in text frames, each with a `type`.

  The server speaks first:

      server -> app   {"type": "challenge", "nonce": "...", "v": 1}
      app -> server   {"type": "auth", "key": "<the app's public key>",
                       "origin": "<the server's address, as the app has it>",
                       "signature": "<Base64>", "app": "<version>"}
      server -> app   {"type": "ready", "device": "<device id>", "ping": <seconds>}

  The signature is over `Joseph.Phone.signed/2`: the origin and the
  nonce. The app names no device. The device is the one its key was
  enrolled for, and `ready` tells the app which that is. Until the
  signature has passed, the only message taken is `auth`, once, within
  `@auth_timeout`, and anything else closes the connection. No more than
  `@max_waiting` connections may be at that stage at once.

  Once the connection is open, the server hands over what
  `Joseph.Phone.Outbox` holds for the app, and more as it comes:

      server -> app   {"type": "notify", "id": 12, "tag": "...",
                       "category": "message" | "permission" | "test",
                       "title": "...", "body": "...", "url": "/..."}
      server -> app   {"type": "dismiss", "id": 13, "tag": "..."}
                      or {"type": "dismiss", "id": 14, "category": "message"}
                      or {"type": "dismiss", "id": 15, "all": true}
      app -> server   {"type": "ack", "id": 12}
                      or {"type": "ack", "id": 12, "shown": false}

  `notify` is a notification to show, which a later one with the same tag
  replaces, and whose `url` is the page a press opens. `dismiss` clears
  the one with a tag, all of a category, or all there are. The app
  acknowledges each by its number, with `shown: false` when Android does
  not let it show a notification, so that the server keeps nothing for
  it. One that is not acknowledged is sent again on the next connection,
  so the app may be given a number twice, and shows it once.

  The app says where adb is reached on the phone (`Joseph.Phone.Adb`),
  when it connects, when that changes, and when the server asks:

      server -> app   {"type": "ask", "what": "adb"}
      app -> server   {"type": "adb", "address": "100.99.0.5", "port": 38605,
                       "kind": "tls" | "tcp"}
                      or {"type": "adb", "port": null} when it finds none

  The app says whether the user has let Joseph ask where the phone is,
  when it connects and when that changes, and answers when it is asked
  (`Joseph.Phone.Location`). The answer is passed to whoever asked and is
  not kept:

      app -> server   {"type": "state", "location": true}
      server -> app   {"type": "ask", "what": "location", "id": "..."}
      app -> server   {"type": "location", "id": "...", "latitude": 51.5,
                       "longitude": -0.1, "accuracy": 12.0,
                       "time": <milliseconds>, "provider": "fused"}
                      or {"type": "location", "id": "...", "error": "off"}

  For the weather, asked of the locked phone, the server asks for a rougher
  answer. The app gives it only just after the assistant gesture, to two
  decimal places, and with no accuracy or provider:

      server -> app   {"type": "ask", "what": "weather", "id": "..."}
      app -> server   {"type": "location", "id": "...", "latitude": 51.5,
                       "longitude": -0.13, "time": <milliseconds>}

  The app says how the phone's screen lock stands when it connects: the
  public half of a key that Android lets it sign with only while the
  phone is unlocked, in Base64 as the connection's key is, and whether
  the phone has a lock that asks for a PIN, a pattern or a password
  (`Joseph.Phone.set_lock/3`, `Joseph.Phone.Unlock`). An app that has no
  such key leaves `key` out:

      app -> server   {"type": "lock", "key": "<Base64>", "secure": true}

  After `ready` the server sends a websocket ping every `ping` seconds.
  The phone's processor sleeps between them and an arriving packet wakes
  it, so the keep-alive is the server's, and the app runs no timer to stay
  connected. A connection that has sent nothing for `@idle_timeout` is
  dropped. Messages of a type this version does not know are ignored, so
  an older server and a newer app can still speak.

  A message is 64 KB at most, in one frame or in several, and the
  process's memory is capped, so a connection that has not said who it is
  cannot make the server hold much.

  What a close means is in its code:

    * 4001, refused: the key is not enrolled, its device is logged out,
      the origin is not this server's, or the signature was not the
      key's. The app's key is no use any more, and the app forgets it.
      The reason is `logged out elsewhere` when another device logged this
      one out, and the app then warns its user (`Notices.kt`). It is said
      again to a later connection that proves it has the key, since the
      phone may have been off at the time. With any other reason, which
      are for a person to read, nobody else is known to have done it.
    * 4002, replaced: the same app opened a newer connection.
    * 1013, try again later: the server could not read the key, or too
      many connections are waiting to say who they are.
    * 1008: the app broke the protocol or took too long.

  A websocket is checked when it opens and then stays open, so the
  handler keeps checking, as the editor's does. Once it knows the device,
  it subscribes to the device's own topics and then looks the key up
  again, so that a logout or a change of key between the first look and
  the subscription is seen one way or the other. It closes at once when
  the device is revoked or its key changes, and looks both up again every
  `@recheck` ms in case a broadcast never arrived. When the key cannot be
  read, which says nothing either way, it does not stay open on trust:
  after a change of key it closes with 1013 at once, and after
  `@unknown_limit` rechecks in a row it does the same. The app then
  connects again, which needs the key read.
  """

  @behaviour WebSock

  require Logger

  alias Joseph.Phone
  alias Joseph.Phone.Outbox

  @version 1
  @auth_timeout 10_000
  @ping 45_000
  @idle_timeout 120_000
  @recheck 30_000
  @unknown_limit 3
  @max_waiting 32
  # The least time between two reports of where adb is that are looked at.
  @adb_every 1_000
  # The least time between two changes of the screen lock that are recorded.
  @lock_every 1_000
  # Nothing the app sends is large.
  @max_message 64 * 1024
  # In words: 8 MB on a 64-bit machine, far more than a connection needs.
  @max_heap 1_000_000

  @refused 4001
  @replaced 4002

  @doc "Takes the app's upgrade. The caller has checked that it is no browser's."
  def upgrade(conn) do
    WebSockAdapter.upgrade(conn, __MODULE__, %{},
      timeout: setting(:idle_timeout, @idle_timeout),
      max_frame_size: @max_message,
      # A message sent in pieces is put together before it is handed
      # over, and Bandit allows 8 MB of that unless told.
      max_fragmented_message_size: @max_message,
      max_heap_size: @max_heap
    )
  end

  @impl true
  def init(_state) do
    state = %{
      phase: :challenge,
      nonce: nil,
      timer: nil,
      key: nil,
      number: nil,
      unknown: 0,
      # The numbers of what this connection has sent from the outbox.
      sent: MapSet.new(),
      # When this connection's last report of where adb is was looked at.
      adb_at: nil,
      # What the app last said of the screen lock on this connection, when
      # that was recorded, and what it has said since and is still to be.
      lock: nil,
      lock_at: nil,
      lock_waiting: nil
    }

    case Phone.waiting(setting(:max_waiting, @max_waiting)) do
      :ok ->
        nonce = Phone.challenge()
        timer = Process.send_after(self(), :auth_timeout, setting(:auth_timeout, @auth_timeout))

        {:push, text(%{type: "challenge", nonce: nonce, v: @version}),
         %{state | nonce: nonce, timer: timer}}

      {:error, :busy} ->
        {:stop, :normal, {1013, "try again later"}, state}
    end
  end

  @impl true
  def handle_in({data, opcode: :text}, %{phase: :challenge} = state) do
    case Jason.decode(data) do
      {:ok, %{"type" => "auth", "key" => key, "origin" => origin, "signature" => signature} = m}
      when is_binary(key) and is_binary(origin) and is_binary(signature) ->
        authenticate(key, origin, signature, m["app"], state)

      _ ->
        {:stop, :normal, {1008, "auth expected"}, state}
    end
  end

  def handle_in({data, opcode: :text}, %{phase: :ready} = state) do
    case Jason.decode(data) do
      {:ok, %{"type" => "ack", "id" => id} = ack} when is_integer(id) ->
        # Only what this connection sent can be acknowledged on it. An
        # app that could not show a notification says so.
        if MapSet.member?(state.sent, id),
          do: Outbox.acked(state.key.device_id, id, ack["shown"] != false)

        {:ok, %{state | sent: MapSet.delete(state.sent, id)}}

      # Whether the user has let Joseph ask where the phone is.
      {:ok, %{"type" => "state", "location" => on?}} when is_boolean(on?) ->
        Joseph.Phone.Location.set(state.key.device_id, on?)
        {:ok, state}

      # The phone's answer to being asked where it is, which goes to
      # whoever asked and is kept nowhere.
      {:ok, %{"type" => "location"} = answer} ->
        Joseph.Phone.Location.answered(state.key.device_id, answer)
        {:ok, state}

      # What the app says of the phone's screen lock: the key it can sign
      # with only while the phone is unlocked, and whether there is a
      # secure lock at all. The same said again changes nothing, and what
      # comes too soon after the last change waits, since the app says a
      # change once.
      {:ok, %{"type" => "lock"} = lock} ->
        {:ok, lock({lock["key"], lock["secure"]}, state)}

      # Where adb is reached on the phone. A report that is not taken is
      # dropped without a word to the app, which can do nothing about it,
      # and with one in the log, since it may be an attempt to point adb
      # somewhere else. Reports that come faster than the phone has any
      # reason to make them are passed over.
      {:ok, %{"type" => "adb"} = report} ->
        now = System.monotonic_time(:millisecond)

        if state.adb_at == nil or now - state.adb_at >= setting(:adb_every, @adb_every) do
          case Joseph.Phone.Adb.report(state.key.device_id, report) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "App socket: a report of where adb is was not taken from device " <>
                  "#{state.key.device_id} (#{refusal(reason)})"
              )
          end

          {:ok, %{state | adb_at: now}}
        else
          {:ok, state}
        end

      # A message of a kind this version does not know is passed over.
      _ ->
        {:ok, state}
    end
  end

  def handle_in(_frame, state), do: {:stop, :normal, {1008, "text expected"}, state}

  defp lock(said, %{lock_waiting: {key, secure}} = state) do
    {new_key, new_secure} = said
    said = {new_key || key, if(is_nil(new_secure), do: secure, else: new_secure)}
    %{state | lock_waiting: said}
  end

  defp lock(said, %{lock: said} = state), do: state

  defp lock(said, state) do
    every = setting(:lock_every, @lock_every)
    since = state.lock_at && System.monotonic_time(:millisecond) - state.lock_at

    if since == nil or since >= every do
      set_lock(said, state)
    else
      Process.send_after(self(), :lock, every - since)
      %{state | lock_waiting: said}
    end
  end

  defp set_lock(said, %{lock: said} = state), do: state

  defp set_lock({key, secure} = said, state) do
    case Phone.set_lock(state.key.device_id, key, secure) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "App socket: the unlock key of device #{state.key.device_id} was not taken " <>
            "(#{reason})"
        )
    end

    %{state | lock: said, lock_at: System.monotonic_time(:millisecond)}
  end

  defp authenticate(public_key, origin, signature, app_version, state) do
    with {:ok, key} <- Phone.authenticate(public_key, origin, state.nonce, signature),
         # Subscribed once the device is known, and the key looked up
         # again after, so that a logout or a change of key between the
         # two is seen one way or the other.
         :ok <- JosephWeb.Endpoint.subscribe(Joseph.Auth.live_socket_id(key.device_id)),
         :ok <- Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(key.device_id)),
         true <- current?(key),
         # The phone is in use, however short the connection.
         true <- Joseph.Auth.check_in(key.device_id) do
      Process.cancel_timer(state.timer)
      Phone.answered()
      number = Phone.connected(key, app_version)
      Process.send_after(self(), :ping, setting(:ping, @ping))
      Process.send_after(self(), :check, setting(:recheck, @recheck))

      ready = %{type: "ready", device: key.device_id, ping: div(setting(:ping, @ping), 1000)}

      state = %{state | phase: :ready, key: key, number: number, nonce: nil, timer: nil}
      {frames, state} = outbox(state)
      {:push, [text(ready) | frames], state}
    else
      unavailable when unavailable in [{:error, :unavailable}, :unknown] ->
        {:stop, :normal, {1013, "try again later"}, state}

      {:error, :logged_out_elsewhere} ->
        {:stop, :normal, {@refused, "logged out elsewhere"}, state}

      _ ->
        # Which of the reasons it was is not said, here or in the log.
        Logger.debug("App socket: a connection was refused")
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

  def handle_info(:lock, %{phase: :ready, lock_waiting: {_key, _secure} = said} = state),
    do: {:ok, set_lock(said, %{state | lock_waiting: nil})}

  # The device was logged out.
  def handle_info(%Phoenix.Socket.Broadcast{event: "disconnect"}, state),
    do: {:stop, :normal, {@refused, logged_out(state)}, state}

  # There is something new for the app in the outbox.
  def handle_info({:phone, :outbox}, %{phase: :ready} = state) do
    case outbox(state) do
      {[], state} -> {:ok, state}
      {frames, state} -> {:push, frames, state}
    end
  end

  # The server wants something of the app now, such as where adb is.
  def handle_info({:phone, :ask, what}, %{phase: :ready} = state) when is_binary(what),
    do: {:push, text(%{type: "ask", what: what}), state}

  # The same, with a number of its own that the answer repeats.
  def handle_info({:phone, :ask, what, id}, %{phase: :ready} = state) when is_binary(what),
    do: {:push, text(%{type: "ask", what: what, id: id}), state}

  # The device's key was replaced or removed. A connection made with the
  # key that is there now stays. When the key cannot be read, the
  # connection goes: the app comes back, and is let in only once it can.
  def handle_info({:phone, :key_changed}, %{phase: :ready} = state) do
    case current?(state.key) do
      true -> {:ok, state}
      false -> {:stop, :normal, {@refused, logged_out(state)}, state}
      :unknown -> {:stop, :normal, {1013, "try again later"}, state}
    end
  end

  # Another connection of the same app has opened. The one with the
  # higher number stays (`Joseph.Phone.connected/2`).
  def handle_info({:phone, :replaced, by}, %{phase: :ready, number: number} = state)
      when by > number,
      do: {:stop, :normal, {@replaced, "replaced"}, state}

  def handle_info(:check, %{phase: :ready} = state) do
    Process.send_after(self(), :check, setting(:recheck, @recheck))

    case current?(state.key) do
      true ->
        # Being connected is use of the device: the app makes no requests.
        if Joseph.Auth.check_in(state.key.device_id),
          do: {:ok, %{state | unknown: 0}},
          else: {:stop, :normal, {@refused, logged_out(state)}, state}

      false ->
        {:stop, :normal, {@refused, logged_out(state)}, state}

      :unknown ->
        if state.unknown + 1 >= setting(:unknown_limit, @unknown_limit),
          do: {:stop, :normal, {1013, "try again later"}, state},
          else: {:ok, %{state | unknown: state.unknown + 1}}
    end
  end

  def handle_info(_message, state), do: {:ok, state}

  defp logged_out(%{key: %Phone.Key{} = key}),
    do: if(Phone.logged_out_elsewhere?(key), do: "logged out elsewhere", else: "logged out")

  defp logged_out(_state), do: "logged out"

  @impl true
  def terminate(_reason, %{phase: :ready, key: key}) do
    Phone.disconnected(key.device_id)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # What the outbox hands this connection that it has not sent yet, as
  # frames. The outbox gives nothing to a connection whose key is no
  # longer its device's, so one that has not yet heard that its key was
  # replaced gets nothing meant for the new one.
  defp outbox(state) do
    fresh = Outbox.take(state.key, state.sent)
    {Enum.map(fresh, &text/1), %{state | sent: Enum.into(fresh, state.sent, & &1.id)}}
  end

  # Why a report was not taken, for the log, without the address it named.
  defp refusal({:held, device_id}), do: "the address is device #{device_id}'s"
  defp refusal(:not_the_phone), do: "the address is not the phone's"
  defp refusal(:unchecked), do: "whose the address is could not be found out"
  defp refusal(_reason), do: "it is no address and port of the tailnet"

  # `Joseph.Phone.current?/1`, or what a test puts in its place to play
  # a database that cannot be read.
  defp current?(key), do: setting(:current, &Phone.current?/1).(key)

  defp text(message), do: {:text, Jason.encode!(message)}

  defp setting(name, default), do: Application.get_env(:joseph, :phone, [])[name] || default
end
