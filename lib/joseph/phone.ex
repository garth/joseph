defmodule Joseph.Phone do
  @moduledoc """
  The Android app's own connection to the server, apart from the pages it
  shows: who may open it, and which apps have it open now.

  The app's pages log in like any browser's, with a cookie. Its native
  code has no cookie, and what it does must go on while no page is open,
  so it holds a key pair of its own instead. The private key is made in
  the phone's Android Keystore and cannot be taken out of it. The public
  key is enrolled here by a page of the app that is already logged in
  (`enrol/3`, from the settings page), so it belongs to that page's
  device: there is one key for a device at most, and nothing here logs
  anyone in.

  To connect (`JosephWeb.AppSocket`) the app is sent a random challenge
  and signs it. `authenticate/4` finds the key the app says is its own
  among the enrolled ones, checks the signature against it, and refuses
  a device that has been revoked. The device is the one the key was
  enrolled for: the app does not name it. So the server stores nothing
  that lets anyone connect, a copy of the database included, and no
  secret crosses the connection.

  The key shows that the same holder is back, and nothing about what
  kind of holder it is: any logged-in page can enrol a key, made by the
  app or by a script. A logged-in page can already do everything in the
  web app, so that is no new power, but it means what arrives over the
  connection is to be read as a logged-in page's word and checked like
  it, never trusted as the phone's (see "What the server takes from the
  connection" in `docs/android-phone-plan.md`).

  Revoking the device (`Joseph.Auth.revoke_device/1`) ends the app's
  connection as it ends the device's pages, and the key goes with the
  device's row. `forget/1` removes the key alone.

  Each connection registers itself under its device, and a change is
  broadcast on `topic/0` as `{:phone_changed, device_id}`.
  """

  import Ecto.Query

  alias Joseph.Auth
  alias Joseph.Auth.Device
  alias Joseph.Phone.Key
  alias Joseph.Repo

  @registry Joseph.Phone.Registry
  @pubsub Joseph.PubSub

  # An X.509 SubjectPublicKeyInfo for a P-256 key is this, then the
  # point: 0x04 and its two coordinates, 65 bytes.
  @spki_prefix Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")
  @point_bytes 65

  # What a signature is made over begins with this, so that a signature
  # the app makes for anything else can never pass as an answer here.
  @domain "joseph-app-auth-v1"

  @nonce_bytes 32

  # The first version of the app that says how the screen lock stands.
  @lock_from "0.5.0"

  ## Enrolling

  @doc """
  Records `public_key` as the key of the app on `device`, in place of any
  key it had. The key is a P-256 public key as X.509
  SubjectPublicKeyInfo, in Base64, which is how Android gives one.

  Returns `{:ok, key}`, `{:error, :invalid_key}` for anything else,
  `{:error, :key_in_use}` for a key another device has, or
  `{:error, :revoked}` for a device that has been logged out. A
  connection open with the earlier key is closed.
  """
  def enrol(%Device{id: device_id}, public_key, app_version \\ nil) do
    with {:ok, point} <- point(public_key),
         true <- on_curve?(point) || {:error, :invalid_key},
         true <- Auth.active_device?(device_id) || {:error, :revoked},
         public_key = Base.encode64(@spki_prefix <> point),
         false <- taken?(device_id, public_key) do
      before = Repo.one(from k in Key, where: k.device_id == ^device_id, select: k.public_key)

      key =
        Repo.insert!(
          %Key{
            device_id: device_id,
            public_key: public_key,
            app_version: version(app_version)
          },
          # Whether the app is sent notifications is the user's choice and
          # stays as it was.
          # Nor does the server go on believing that a new key's holder
          # lets Joseph ask where the phone is: the app says so itself
          # when it connects. When the phone was asked stays, so that a new
          # key is held to the same limits. The key that shows the phone
          # is unlocked goes too, and the new key's holder gives its own
          # when it connects (`set_lock/3`). The same key enrolled again
          # is the same app, whose unlock key stays.
          on_conflict:
            {:replace,
             [
               :public_key,
               :app_version,
               :location,
               :connected_at,
               :disconnected_at,
               :updated_at
             ] ++ if(before == public_key, do: [], else: [:unlock_key, :lock_secure])},
          conflict_target: :device_id,
          returning: true
        )

      # What waited was for the holder of the key before, if there was
      # one, and is not handed to another.
      unless before == public_key, do: Joseph.Phone.Outbox.clear(device_id)

      changed(device_id, :key_changed)
      {:ok, key}
    else
      true -> {:error, :key_in_use}
      error -> error
    end
  rescue
    # Another device took the key between the look and the insert.
    Ecto.ConstraintError -> {:error, :key_in_use}
  end

  # A key is one device's. An app makes a new one each time it is
  # connected, so the same key coming from another device is not the app.
  defp taken?(device_id, public_key) do
    Repo.exists?(from k in Key, where: k.public_key == ^public_key and k.device_id != ^device_id)
  end

  @doc """
  Removes the key of the app on `device`, with anything still queued for
  it, and closes its connection.
  """
  def forget(%Device{id: device_id}) do
    Repo.delete_all(from k in Key, where: k.device_id == ^device_id)
    Joseph.Phone.Outbox.clear(device_id)
    changed(device_id, :key_changed)
    :ok
  end

  @doc """
  Turns notifications to the app on `device` on or off
  (`Joseph.Phone.Outbox`). Off also drops what was queued for it and has
  the app clear what it was sent. Returns `:ok`, or
  `{:error, :not_enrolled}` when the device has no app.
  """
  def set_notifications(%Device{id: device_id}, on?) when is_boolean(on?) do
    case Repo.update_all(from(k in Key, where: k.device_id == ^device_id),
           set: [notifications: on?]
         ) do
      {0, _} ->
        {:error, :not_enrolled}

      _ ->
        unless on?, do: Joseph.Phone.Outbox.silence(device_id)
        changed(device_id)
        :ok
    end
  end

  # The point of a key given as Base64 SubjectPublicKeyInfo.
  defp point(public_key) when is_binary(public_key) do
    case Base.decode64(public_key) do
      {:ok, <<@spki_prefix, point::binary-size(@point_bytes)>>} -> {:ok, point}
      _ -> {:error, :invalid_key}
    end
  end

  defp point(_public_key), do: {:error, :invalid_key}

  # A point that is not on the curve cannot be a key. OpenSSL checks it
  # when it is asked to agree a secret with it.
  defp on_curve?(<<4, _::binary>> = point) do
    {_public, private} = :crypto.generate_key(:ecdh, :secp256r1)
    is_binary(:crypto.compute_key(:ecdh, point, private, :secp256r1))
  rescue
    _ -> false
  end

  defp on_curve?(_point), do: false

  defp version(version) when is_binary(version), do: String.slice(version, 0, 40)
  defp version(_version), do: nil

  ## Connecting

  @doc "A challenge for an app to sign: random, and used for one connection."
  def challenge,
    do: @nonce_bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  @doc """
  The bytes an app signs to answer `nonce` at the server it reaches at
  `origin`. The app in `android/` builds the same (`Protocol.signed`).
  The origin is in them so that an answer given to one server is no
  answer at another.
  """
  def signed(origin, nonce), do: Enum.join([@domain, origin, nonce], "\n")

  @doc """
  Checks an app's answer to a challenge. The app says which key is its
  own (`public_key`, as it was enrolled) and the address it reaches the
  server at (`origin`), and `signature` is an ECDSA signature with
  SHA-256 over `signed/2`, DER-encoded and in Base64, made with that key.

  The app names no device: the device is the one the key was enrolled
  for, which only the server knows. So nothing a page tells the app can
  make it answer as another device.

  Returns `{:ok, key}`; `{:error, :logged_out_elsewhere}` when all of that
  holds and another device has logged the app's out, which only the
  holder of its key is told; `{:error, :refused}` when the origin is not one
  of the server's (`JosephWeb.Origins`), the key is not enrolled, its
  device is revoked, or the signature is not the key's; or
  `{:error, :unavailable}` when the key could not be read, which says
  nothing about the app, so it should try again.
  """
  def authenticate(public_key, origin, nonce, signature)
      when is_binary(public_key) and is_binary(origin) and is_binary(nonce) and
             is_binary(signature) do
    with true <- JosephWeb.Origins.allowed?(origin),
         {:ok, signature} <- Base.decode64(signature),
         # However the app wrote its key, it is looked up as it is stored.
         {:ok, point} <- point(public_key),
         {:ok, {%Key{} = key, %Device{} = device}} <-
           fetch_by_key(Base.encode64(@spki_prefix <> point)),
         true <- valid?(key, signed(origin, nonce), signature) do
      cond do
        is_nil(device.revoked_at) -> {:ok, key}
        Auth.logged_out_elsewhere?(device) -> {:error, :logged_out_elsewhere}
        true -> {:error, :refused}
      end
    else
      {:error, :unavailable} -> {:error, :unavailable}
      _ -> {:error, :refused}
    end
  end

  def authenticate(_public_key, _origin, _nonce, _signature), do: {:error, :refused}

  # The enrolled key that is `public_key`, with its device, which may have
  # been logged out. `{:ok, nil}` when there is none.
  defp fetch_by_key(public_key) do
    {:ok,
     Repo.one(
       from k in Key,
         join: d in Device,
         on: d.id == k.device_id,
         where: k.public_key == ^public_key,
         select: {k, d}
     )}
  rescue
    _ -> {:error, :unavailable}
  end

  defp valid?(%Key{public_key: public_key}, message, signature) do
    case point(public_key) do
      {:ok, point} -> :crypto.verify(:ecdsa, :sha256, message, signature, [point, :secp256r1])
      _ -> false
    end
  rescue
    # A signature that is not DER.
    _ -> false
  end

  ## The screen lock

  @doc """
  Records what the app on `device_id` says of the phone's screen lock,
  over its own connection: `unlock_key`, the public half of a key that
  Android lets the app sign with only while the phone is unlocked, in the
  form `enrol/3` takes, and `secure`, whether the phone has a lock that
  asks for a PIN, a pattern or a password. Either may be `nil`, which
  leaves what is recorded as it is: an app cannot take its unlock key
  away again, so nothing that speaks for the app can switch the check in
  `Joseph.Phone.Unlock` off. A new connection key does (`enrol/3`).

  Returns `:ok`, `{:error, :invalid_key}` for a key that is no P-256 key
  or is the connection's own, or `{:error, :not_enrolled}`. When a key is
  refused and the app gave a good one before, `secure` is recorded all
  the same. Without one it is not, so that an app whose first key is
  refused counts as having said nothing (`unlock_key/1`).
  """
  def set_lock(device_id, unlock_key, secure) when is_binary(device_id) do
    with {:error, :invalid_key} = error <- record_lock(device_id, unlock_key, secure) do
      if match?({:ok, key} when is_binary(key), unlock_key(device_id)),
        do: record_lock(device_id, nil, secure)

      error
    end
  end

  defp record_lock(device_id, unlock_key, secure) do
    with {:ok, unlock_key} <- lock_key(unlock_key),
         %Key{} = key <- Repo.one(from k in Key, where: k.device_id == ^device_id),
         # The connection's key signs while the phone is locked, so it is
         # no proof of an unlock.
         false <- unlock_key != nil and unlock_key == key.public_key do
      set =
        [unlock_key: unlock_key, lock_secure: if(is_boolean(secure), do: secure)]
        |> Enum.reject(fn {_field, value} -> is_nil(value) end)
        |> Enum.reject(fn {field, value} -> Map.fetch!(key, field) == value end)

      if set != [] do
        Repo.update_all(from(k in Key, where: k.device_id == ^device_id), set: set)
        changed(device_id)
      end

      :ok
    else
      nil -> {:error, :not_enrolled}
      true -> {:error, :invalid_key}
      error -> error
    end
  end

  defp lock_key(nil), do: {:ok, nil}

  defp lock_key(key) do
    with {:ok, point} <- point(key),
         true <- on_curve?(point) || {:error, :invalid_key},
         do: {:ok, Base.encode64(@spki_prefix <> point)}
  end

  @doc """
  The unlock key of the app on `device_id`, as `set_lock/3` recorded it:
  `{:ok, key}`, `{:ok, nil}` when the device has no app or its app gave
  none, `{:error, :unsaid}` when its app is one that says how the lock
  stands and has yet to, which it does as it connects, or
  `{:error, :unavailable}` when it could not be read. Every app is taken
  to say it but one that gave a version before #{@lock_from}.
  """
  def unlock_key(device_id) when is_binary(device_id) do
    case Repo.one(
           from k in Key,
             join: d in Device,
             on: d.id == k.device_id,
             where: k.device_id == ^device_id and is_nil(d.revoked_at)
         ) do
      nil -> {:ok, nil}
      %Key{unlock_key: nil, lock_secure: nil} = key -> unsaid(key.app_version)
      %Key{unlock_key: unlock_key} -> {:ok, unlock_key}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp unsaid(app_version) do
    with version when is_binary(version) <- app_version,
         {:ok, version} <- Version.parse(version),
         :lt <- Version.compare(%{version | pre: []}, @lock_from) do
      {:ok, nil}
    else
      _ -> {:error, :unsaid}
    end
  end

  @doc """
  Whether `signature`, an ECDSA signature with SHA-256 in DER, is
  `public_key`'s over `message`. The key is one that `enrol/3` or
  `set_lock/3` stored.
  """
  def signed_by?(public_key, message, signature)
      when is_binary(public_key) and is_binary(message) and is_binary(signature),
      do: valid?(%Key{public_key: public_key}, message, signature)

  @doc """
  Whether `key` is still the key of its device, and the device can still
  log in: `true`, `false`, or `:unknown` when it could not be read. An
  open connection asks this when it is told the key has changed, and
  again from time to time, and does not stay open on `:unknown` for long.
  """
  def current?(%Key{public_key: public_key, device_id: device_id}) do
    case fetch_by_key(public_key) do
      {:ok, {%Key{device_id: ^device_id}, %Device{revoked_at: nil}}} -> true
      {:ok, _} -> false
      {:error, :unavailable} -> :unknown
    end
  end

  @doc """
  Whether the device of `key` was logged out from another one
  (`Joseph.Auth.logged_out_elsewhere?/1`), `false` when that could not be
  read.
  """
  def logged_out_elsewhere?(%Key{device_id: device_id}) do
    case Repo.get(Device, device_id) do
      %Device{} = device -> Auth.logged_out_elsewhere?(device)
      nil -> false
    end
  rescue
    _ -> false
  end

  @doc """
  Notes that the calling process is the connection of the app that holds
  `key`, and returns the connection's number. An app has one connection:
  the earlier ones of the same device are told of this one, and each
  closes if its own number is the lower (`{:phone, :replaced, number}`
  on `device_topic/1`). Two that open at the same moment hear of each
  other, and the numbers leave exactly one of them open.
  """
  def connected(%Key{device_id: device_id}, app_version \\ nil) do
    number = System.unique_integer([:monotonic, :positive])
    {:ok, _} = Registry.register(@registry, device_id, number)

    Phoenix.PubSub.broadcast_from(
      @pubsub,
      self(),
      device_topic(device_id),
      {:phone, :replaced, number}
    )

    set = [connected_at: DateTime.utc_now(), disconnected_at: nil]
    set = if version(app_version), do: [{:app_version, version(app_version)} | set], else: set
    Repo.update_all(from(k in Key, where: k.device_id == ^device_id), set: set)

    changed(device_id)
    number
  end

  @doc "Notes that the calling process, a connection of `device_id`'s app, is closing."
  def disconnected(device_id) do
    Registry.unregister(@registry, device_id)

    unless connected?(device_id) do
      Repo.update_all(from(k in Key, where: k.device_id == ^device_id),
        set: [disconnected_at: DateTime.utc_now()]
      )
    end

    changed(device_id)
    :ok
  end

  @doc "Whether the app on `device_id` has its connection open now."
  def connected?(device_id), do: Registry.lookup(@registry, device_id) != []

  ## Connections that have not said who they are

  @doc """
  Counts the calling process among the connections that have not passed
  the challenge yet, unless there are `limit` of them already. Returns
  `:ok` or `{:error, :busy}`. The count is what keeps a flood of
  connections that never answer from each holding a process for the
  whole time allowed.
  """
  def waiting(limit) do
    if Registry.count_match(@registry, :challenge, :_) >= limit do
      {:error, :busy}
    else
      {:ok, _} = Registry.register(@registry, :challenge, nil)
      :ok
    end
  end

  @doc "The calling process has passed the challenge and no longer counts as waiting."
  def answered do
    Registry.unregister(@registry, :challenge)
    :ok
  end

  ## What the settings page shows

  @doc """
  The app on `device_id` as the server knows it: `nil` when none is
  enrolled, otherwise whether it is connected now, when it last connected
  and disconnected, and the app's version.
  """
  def status(device_id) do
    case Repo.one(from k in Key, where: k.device_id == ^device_id) do
      nil -> nil
      key -> status_of(key)
    end
  end

  @doc "`status/1` of every device that can still log in and has an app enrolled, by device ID."
  def statuses do
    Repo.all(
      from k in Key,
        join: d in Device,
        on: d.id == k.device_id,
        where: is_nil(d.revoked_at)
    )
    |> Map.new(&{&1.device_id, status_of(&1)})
  end

  defp status_of(%Key{} = key) do
    %{
      connected: connected?(key.device_id),
      notifications: key.notifications,
      location: key.location,
      adb:
        key.adb_at &&
          %{
            address: key.adb_address,
            port: key.adb_port,
            kind: key.adb_kind,
            node: key.adb_node,
            at: key.adb_at
          },
      enrolled_at: key.inserted_at,
      connected_at: key.connected_at,
      disconnected_at: key.disconnected_at,
      app_version: key.app_version,
      # Whether a send that the assistant gesture makes must show that
      # the phone was unlocked, and whether the phone has a secure lock,
      # which is `nil` until the app has said.
      unlock: key.unlock_key != nil,
      lock_secure: key.lock_secure
    }
  end

  ## Topics

  @doc "Subscribes the caller to `{:phone_changed, device_id}`."
  def subscribe, do: Phoenix.PubSub.subscribe(@pubsub, topic())

  @doc "The topic that says an app was enrolled, forgotten, connected or disconnected."
  def topic, do: "phone"

  @doc "The topic of one device's connections, for telling them to close."
  def device_topic(device_id), do: "phone:" <> device_id

  defp changed(device_id, to_connections \\ nil) do
    if to_connections do
      Phoenix.PubSub.broadcast(@pubsub, device_topic(device_id), {:phone, to_connections})
    end

    Phoenix.PubSub.broadcast(@pubsub, topic(), {:phone_changed, device_id})
  end
end
