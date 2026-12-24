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
end
