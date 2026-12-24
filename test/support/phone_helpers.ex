defmodule Joseph.PhoneHelpers do
  @moduledoc """
  Plays the Android app's side of `Joseph.Phone` in tests: a key pair as
  the Android Keystore would hold one, and the answer to a challenge.
  """

  # The start of an X.509 SubjectPublicKeyInfo for a P-256 key.
  @spki_prefix Base.decode16!("3059301306072A8648CE3D020106082A8648CE3D030107034200")

  @doc "A new key pair: the public key as the app hands it over, and the private key."
  def key_pair do
    {point, private} = :crypto.generate_key(:ecdh, :secp256r1)
    {Base.encode64(@spki_prefix <> point), private}
  end

  @doc """
  The app's signature for `nonce`, as it sends it, made for the server at
  `origin`: this one's own address unless another is given.
  """
  def sign(private, nonce, origin \\ origin()) do
    :ecdsa
    |> :crypto.sign(:sha256, Joseph.Phone.signed(origin, nonce), [private, :secp256r1])
    |> Base.encode64()
  end

  @doc """
  What the page sends with the words of an assistant gesture when the
  app has shown the phone is unlocked (`Joseph.Phone.Unlock`): the nonce,
  the address and the unlock key's signature over them and `text`, as
  JSON.
  """
  def unlock_proof(private, nonce, text, origin \\ origin()) do
    signature =
      :ecdsa
      |> :crypto.sign(:sha256, Joseph.Phone.Unlock.signed(origin, nonce, text), [
        private,
        :secp256r1
      ])
      |> Base.encode64()

    Jason.encode!(%{nonce: nonce, origin: origin, signature: signature})
  end

  @doc "The address the app reaches the server at, as the app has it."
  def origin, do: JosephWeb.Endpoint.url()

  @doc "A logged-in device, as a browser or the app's WebView makes one."
  def device(name \\ "Joseph app on Android") do
    "/login/link/" <> token = URI.parse(Joseph.Auth.create_login_link().url).path
    {:ok, device, _token} = Joseph.Auth.redeem_login_link(token, name)
    device
  end

  @doc """
  A process that stands for the connection of the app that `key` is for,
  and answers when it is asked where it is for the weather
  (`Joseph.Phone.Location.nearby/2`): with `answer`, a map as the app
  sends it, or not at all when it is `:silent`. The test is sent `{:app,
  pid}` and, for each question, `{:asked_for_weather, pid}`.
  """
  def weather_app(key, answer) do
    test = self()

    pid =
      spawn(fn ->
        Phoenix.PubSub.subscribe(Joseph.PubSub, Joseph.Phone.device_topic(key.device_id))
        Joseph.Phone.connected(key)
        send(test, {:connected, self()})
        send(test, {:app, self()})
        weather_answers(key.device_id, answer, test)
      end)

    ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)

    receive do
      {:connected, ^pid} -> pid
    after
      1000 -> raise "the app did not connect"
    end
  end

  defp weather_answers(device_id, answer, test) do
    receive do
      {:phone, :ask, "weather", id} ->
        send(test, {:asked_for_weather, self()})

        if answer != :silent,
          do: Joseph.Phone.Location.answered(device_id, Map.put(answer, "id", id))

      _other ->
        :ok
    end

    weather_answers(device_id, answer, test)
  end
end
