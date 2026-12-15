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
  and signs it. `authenticate/3` checks the signature against the key
  enrolled for the device the app names, and refuses a device that has
  been revoked. So the server stores nothing that lets anyone connect, a
  copy of the database included, and no secret crosses the connection.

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

  ## Enrolling

  @doc """
  Records `public_key` as the key of the app on `device`, in place of any
  key it had. The key is a P-256 public key as X.509
  SubjectPublicKeyInfo, in Base64, which is how Android gives one.

  Returns `{:ok, key}`, `{:error, :invalid_key}` for anything else, or
  `{:error, :revoked}` for a device that has been logged out. A
  connection open with the earlier key is closed.
  """
  def enrol(%Device{id: device_id}, public_key, app_version \\ nil) do
    with {:ok, point} <- point(public_key),
         true <- on_curve?(point) || {:error, :invalid_key},
         true <- Auth.active_device?(device_id) || {:error, :revoked} do
      key =
        Repo.insert!(
          %Key{
            device_id: device_id,
            public_key: Base.encode64(@spki_prefix <> point),
            app_version: version(app_version)
          },
          on_conflict:
            {:replace, [:public_key, :app_version, :connected_at, :disconnected_at, :updated_at]},
          conflict_target: :device_id,
          returning: true
        )

      changed(device_id, :key_changed)
      {:ok, key}
    end
  end

  @doc "Removes the key of the app on `device`, and closes its connection."
  def forget(%Device{id: device_id}) do
    Repo.delete_all(from k in Key, where: k.device_id == ^device_id)
    changed(device_id, :key_changed)
    :ok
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
  The bytes an app signs to answer `nonce` as the device `device_id`. The
  app in `android/` builds the same (`Protocol.signed`).
  """
  def signed(device_id, nonce), do: Enum.join([@domain, device_id, nonce], "\n")

  @doc """
  Checks an app's answer to a challenge: `signature` is an ECDSA
  signature with SHA-256 over `signed/2`, DER-encoded and in Base64, made
  with the key enrolled for `device_id`.

  Returns `{:ok, key}`; `{:error, :refused}` when the device is unknown
  or revoked, has no key, or the signature is not that key's; or
  `{:error, :unavailable}` when the key could not be read, which says
  nothing about the app, so it should try again.
  """
  def authenticate(device_id, nonce, signature)
      when is_binary(device_id) and is_binary(nonce) and is_binary(signature) do
    with {:ok, device_id} <- Ecto.UUID.cast(device_id),
         {:ok, signature} <- Base.decode64(signature),
         {:ok, %Key{} = key} <- fetch(device_id),
         true <- valid?(key, signed(device_id, nonce), signature) do
      {:ok, key}
    else
      {:error, :unavailable} -> {:error, :unavailable}
      _ -> {:error, :refused}
    end
  end

  def authenticate(_device_id, _nonce, _signature), do: {:error, :refused}

  # The key of a device that can still log in, `{:ok, nil}` when there
  # is none.
  defp fetch(device_id) do
    {:ok,
     Repo.one(
       from k in Key,
         join: d in Device,
         on: d.id == k.device_id,
         where: k.device_id == ^device_id and is_nil(d.revoked_at)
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

  @doc """
  Whether `key` is still the key of its device, and the device can still
  log in. An open connection asks this again from time to time.
  """
  def current?(%Key{device_id: device_id, public_key: public_key}) do
    case fetch(device_id) do
      {:ok, %Key{public_key: ^public_key}} -> true
      {:ok, _} -> false
      # Not known just now: the connection stays, and asks again.
      {:error, :unavailable} -> true
    end
  end

  @doc """
  Notes that the calling process is the connection of the app that holds
  `key`. An earlier connection of the same device is told to close: an
  app has one.
  """
  def connected(%Key{device_id: device_id}, app_version \\ nil) do
    Phoenix.PubSub.broadcast_from(
      @pubsub,
      self(),
      device_topic(device_id),
      {:phone, :replaced, self()}
    )

    {:ok, _} = Registry.register(@registry, device_id, nil)

    set = [connected_at: DateTime.utc_now(), disconnected_at: nil]
    set = if version(app_version), do: [{:app_version, version(app_version)} | set], else: set
    Repo.update_all(from(k in Key, where: k.device_id == ^device_id), set: set)

    changed(device_id)
    :ok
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
      enrolled_at: key.inserted_at,
      connected_at: key.connected_at,
      disconnected_at: key.disconnected_at,
      app_version: key.app_version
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
