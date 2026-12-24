defmodule Joseph.Push.Message do
  @moduledoc """
  Builds a Web Push request: the encrypted body (RFC 8291, `aes128gcm`)
  and the header that identifies the server (VAPID, RFC 8292).

  Nothing here talks to the network or the database.
  """

  @curve :prime256v1

  @doc "A new P-256 key pair as `{public, private}`, both raw bytes."
  def generate_key, do: :crypto.generate_key(:ecdh, @curve)

  @doc """
  Whether `p256dh` (raw bytes) is a public key on the curve, which
  `encrypt/3` can use: an uncompressed point that is not just the right
  length.
  """
  def valid_key?(<<4, _::binary-size(64)>> = p256dh) do
    {_public, private} = generate_key()
    _ = :crypto.compute_key(:ecdh, p256dh, private, @curve)
    true
  rescue
    _ -> false
  end

  def valid_key?(_p256dh), do: false

  @doc """
  Encrypts `payload` for a browser whose subscription has the public key
  `p256dh` and the secret `auth` (both raw bytes). Only that browser can
  read the result.
  """
  def encrypt(payload, p256dh, auth) when byte_size(p256dh) == 65 and byte_size(auth) == 16 do
    {public, private} = generate_key()
    salt = :crypto.strong_rand_bytes(16)
    shared = :crypto.compute_key(:ecdh, p256dh, private, @curve)

    key_info = "WebPush: info" <> <<0>> <> p256dh <> public
    input = hkdf(auth, shared, key_info, 32)
    key = hkdf(salt, input, "Content-Encoding: aes128gcm" <> <<0>>, 16)
    nonce = hkdf(salt, input, "Content-Encoding: nonce" <> <<0>>, 12)

    # The byte 2 marks the end of the last, and only, record.
    {encrypted, tag} =
      :crypto.crypto_one_time_aead(:aes_128_gcm, key, nonce, payload <> <<2>>, "", true)

    salt <> <<4096::32, byte_size(public)>> <> public <> encrypted <> tag
  end

  @doc """
  The `Authorization` header that tells the push service at `endpoint`
  which server is sending. `contact` is a `mailto:` or `https:` address
  the service can use to reach whoever runs it.
  """
  def authorization(endpoint, contact, public, private, now \\ System.os_time(:second)) do
    %URI{scheme: scheme, host: host, port: port} = URI.parse(endpoint)
    default? = port == URI.default_port(scheme)
    audience = "#{scheme}://#{host}" <> if(default?, do: "", else: ":#{port}")

    signed =
      encode(%{typ: "JWT", alg: "ES256"}) <>
        "." <> encode(%{aud: audience, exp: now + 12 * 60 * 60, sub: contact})

    der = :crypto.sign(:ecdsa, :sha256, signed, [private, @curve])
    {:"ECDSA-Sig-Value", r, s} = :public_key.der_decode(:"ECDSA-Sig-Value", der)
    signature = <<r::unsigned-size(256), s::unsigned-size(256)>>

    "vapid t=#{signed}.#{b64(signature)}, k=#{b64(public)}"
  end

  def b64(bytes), do: Base.url_encode64(bytes, padding: false)

  defp encode(map), do: map |> Jason.encode!() |> b64()

  # HKDF with SHA-256, for outputs of up to 32 bytes.
  defp hkdf(salt, input, info, length) do
    key = :crypto.mac(:hmac, :sha256, salt, input)
    :hmac |> :crypto.mac(:sha256, key, info <> <<1>>) |> binary_part(0, length)
  end
end
