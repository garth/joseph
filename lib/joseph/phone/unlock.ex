defmodule Joseph.Phone.Unlock do
  @moduledoc """
  Proof that the phone was unlocked when the words of its assistant
  gesture were sent to Joseph.

  The gesture works over the lock screen, and its words go to Joseph only
  once the phone is unlocked. Until this check, what stood between
  someone holding the locked phone and a message to Joseph was the app's
  and the page's own account of the lock: a fault in either that reported
  an unlock that had not happened would have sent the words. Now Android
  has to agree. The app holds a second key, made in the Android Keystore
  so that it signs only while the phone is unlocked, and gives the public
  half to the server over its own connection (`Joseph.Phone.set_lock/3`).
  A send that the page marks as the gesture's is then taken only with a
  signature from that key:

    1. A dictation that the gesture started gets a nonce with its final
       text (`issue/1`, from `JosephWeb.DictationChannel`): random, kept
       here for the device, good for one send and for `@ttl`.
    2. When the page is about to send, it asks the app to sign
       `signed/3`: this module's own first line, the server's address as
       the app has it, the nonce, and the SHA-256 of the words to be
       sent. The first line keeps the signature from passing as an answer
       to the connection's challenge, which the other key signs, and the
       hash ties it to these words.
    3. The page sends the words with the nonce, the address and the
       signature, and `check/3` verifies them before the message goes to
       Joseph.

  The check is asked for when the device's app has given an unlock key.
  The app makes one from Android 15, where the bugs Android 12 to 14 had
  in such keys are fixed. A device without one (a browser, an older app,
  an older Android, an app that was never connected in the settings) is
  taken at its word as before, and `check/3` passes it.

  What it does not cover: a send the page does not mark. The mark is the
  page's, so this is a guard against faults in the app's and the page's
  handling of the lock, where Android's own word replaces theirs. It is
  no guard against a page that means harm, which is logged in and can
  send a message with no gesture at all. For the same reason the unlock
  key is a logged-in page's word, as the connection's key is
  (`Joseph.Phone`).

  A phone that a trust agent holds open (a paired watch, a trusted place)
  counts as unlocked for Android, and so for this key.

  Nothing here is logged but the device and which of the reasons a send
  was refused for: no words, nonce or signature. `JosephWeb.DashboardLive`
  writes a line for each send of the gesture's that was accepted: the
  device, whether a proof signed it and what the app said of the lock.
  """

  use GenServer

  alias Joseph.Phone

  # What the signature is made over begins with this. The connection's
  # challenge begins with another (`Joseph.Phone.signed/2`).
  @domain "joseph-unlock-v1"
  @nonce_bytes 32
  # How long the nonce of a dictation is good for, which has to cover the
  # user unlocking the phone.
  @ttl :timer.minutes(5)

  def start_link(opts) do
    GenServer.start_link(__MODULE__, %{}, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Whether a send that the gesture makes on `device_id` must come with a
  proof: `true` when its app has given an unlock key, `false` when not,
  `:unknown` when that could not be read, or the app has yet to say how
  the lock stands, in which case `check/3` refuses.
  """
  def required?(device_id) do
    case Phone.unlock_key(device_id) do
      {:ok, nil} -> false
      {:ok, _key} -> true
      {:error, _reason} -> :unknown
    end
  end

  @doc """
  A nonce for the words of a dictation that the gesture started on
  `device_id`, in place of any the device had, or `nil` when no proof is
  asked of the device. `now` is a time in milliseconds, for tests.
  """
  def issue(device_id, now \\ now()) when is_binary(device_id) do
    if required?(device_id) == true do
      nonce = @nonce_bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
      GenServer.call(__MODULE__, {:issue, device_id, nonce, now + ttl()})
      nonce
    end
  catch
    # Without a nonce the send is refused, and the words stay in the box.
    :exit, _reason -> nil
  end

  @doc """
  The bytes the app signs to show the phone is unlocked as `text` is
  sent: `nonce` from `issue/1`, and `origin`, the address it reaches the
  server at, so that a signature made for one server is none at another.
  The app in `android/` builds the same (`UnlockProof.signed`).
  """
  def signed(origin, nonce, text) do
    Enum.join([@domain, origin, nonce, Base.encode64(:crypto.hash(:sha256, text))], "\n")
  end

  @doc """
  Checks the proof that came with `text`, a message the page says the
  gesture is sending from `device_id`. `proof` is what the page passed
  on from the app, a map with `"nonce"`, `"origin"` and `"signature"`
  (DER, in Base64), or `nil` when it had none.

  Returns `:ok` when the signature is the device's unlock key's over
  `signed/3` and the nonce is the one the device was given, unused and
  not expired, and also when no proof is asked of the device
  (`required?/1`). Otherwise `{:error, reason}`: `:missing` (no proof
  came), `:stale` (the nonce is not the device's, was used or has
  expired), `:origin` (the address is not this server's), `:signature`,
  `:unsaid` (the app was only just enrolled and has yet to say how the
  lock stands) or `:unavailable` (the key could not be read). A nonce is spent by the
  first check it is offered to, whatever comes of the rest.
  """
  def check(device_id, text, proof, now \\ now()) when is_binary(device_id) and is_binary(text) do
    case Phone.unlock_key(device_id) do
      {:ok, nil} -> :ok
      {:ok, key} -> verify(device_id, key, text, proof, now)
      {:error, reason} -> {:error, reason}
    end
  end

  defp verify(
         device_id,
         key,
         text,
         %{"nonce" => nonce, "origin" => origin, "signature" => signature},
         now
       )
       when is_binary(nonce) and is_binary(origin) and is_binary(signature) do
    with :ok <- take(device_id, nonce, now),
         true <- JosephWeb.Origins.allowed?(origin) || {:error, :origin},
         {:ok, signature} <- Base.decode64(signature),
         true <- Phone.signed_by?(key, signed(origin, nonce, text), signature) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :signature}
    end
  end

  defp verify(_device_id, _key, _text, _proof, _now), do: {:error, :missing}

  defp take(device_id, nonce, now) do
    GenServer.call(__MODULE__, {:take, device_id, nonce, now})
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp ttl, do: Application.get_env(:joseph, :phone, [])[:unlock_ttl] || @ttl

  @impl true
  def init(nonces), do: {:ok, nonces}

  @impl true
  def handle_call({:issue, device_id, nonce, expires}, _from, nonces) do
    # What has expired goes, so that the table holds one entry at most for
    # each device that used the gesture in the last `@ttl`.
    nonces = Map.reject(nonces, fn {_device, {_nonce, until}} -> until <= expires - ttl() end)
    {:reply, :ok, Map.put(nonces, device_id, {nonce, expires})}
  end

  def handle_call({:take, device_id, nonce, now}, _from, nonces) do
    case nonces do
      %{^device_id => {held, expires}} ->
        if Plug.Crypto.secure_compare(held, nonce) do
          reply = if now < expires, do: :ok, else: {:error, :stale}
          {:reply, reply, Map.delete(nonces, device_id)}
        else
          {:reply, {:error, :stale}, nonces}
        end

      _ ->
        {:reply, {:error, :stale}, nonces}
    end
  end
end
