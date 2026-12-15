defmodule Joseph.PhoneTest do
  use Joseph.DataCase

  import Joseph.PhoneHelpers

  alias Joseph.Auth
  alias Joseph.Phone

  # A key pair and a signature made by Java's own EC code, as the Android
  # app makes them: the public key from `PublicKey.getEncoded()` and the
  # signature from `Signature.getInstance("SHA256withECDSA")` over the
  # bytes below.
  @java_device "6f1d2c3b-4a59-4e87-9c10-2b3a4d5e6f70"
  @java_nonce "c2FtcGxlLW5vbmNlLWZvci10aGUtam9zZXBoLWFwcA"
  @java_public "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEb9L3PNNb92s7GbaJiTAD9sipt31wwcGSVeDD7Cg2xge/eQaiugxZRvqqLVWL9vWDtdnAH9m59lWbbg/coHiMng=="
  @java_signature "MEQCIF1pGeOBqZiDRQv1wCNNIiyBsiWe4WD3tluFNohBLOfjAiAAh+Z/GFBu2pqGqSgAaDp2WNGJNhM6dIhMAIoc3IQg9A=="

  describe "enrol/3" do
    test "records a P-256 key for the device and replaces an earlier one" do
      device = device()
      {public, _private} = key_pair()

      assert {:ok, key} = Phone.enrol(device, public, "0.2.0")
      assert key.device_id == device.id
      assert key.public_key == public
      assert key.app_version == "0.2.0"

      {other, _private} = key_pair()
      assert {:ok, replaced} = Phone.enrol(device, other)
      assert replaced.public_key == other
      assert Repo.aggregate(Phone.Key, :count) == 1
    end

    test "takes nothing that is not a P-256 public key" do
      device = device()
      {public, _private} = key_pair()
      raw = Base.decode64!(public)

      # A point that is not on the curve.
      off_curve = binary_part(raw, 0, byte_size(raw) - 1) <> <<0>>
      # A key of another curve, P-384.
      {p384, _} = :crypto.generate_key(:ecdh, :secp384r1)

      for bad <- [
            "",
            "not base64!",
            Base.encode64("short"),
            Base.encode64(off_curve),
            Base.encode64(p384),
            Base.encode64(raw <> <<0>>),
            Base.url_encode64(raw, padding: false) <> "-_",
            nil,
            42
          ] do
        assert Phone.enrol(device, bad) == {:error, :invalid_key}
      end

      assert Phone.status(device.id) == nil
    end

    test "refuses a device that has been logged out" do
      device = device()
      {public, _private} = key_pair()
      Auth.revoke_device(device.id)

      assert Phone.enrol(device, public) == {:error, :revoked}
    end

    test "says so on the topic" do
      Phone.subscribe()
      device = device()
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)

      device_id = device.id
      assert_receive {:phone_changed, ^device_id}
    end
  end

  describe "authenticate/3" do
    setup do
      device = device()
      {public, private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)
      %{device: device, private: private}
    end

    test "takes the key's signature over the challenge", %{device: device, private: private} do
      nonce = Phone.challenge()
      assert {:ok, key} = Phone.authenticate(device.id, nonce, sign(private, device.id, nonce))
      assert key.device_id == device.id
    end

    test "refuses a signature over another challenge", %{device: device, private: private} do
      signature = sign(private, device.id, Phone.challenge())
      assert Phone.authenticate(device.id, Phone.challenge(), signature) == {:error, :refused}
    end

    test "refuses another key's signature", %{device: device} do
      {_public, other} = key_pair()
      nonce = Phone.challenge()

      assert Phone.authenticate(device.id, nonce, sign(other, device.id, nonce)) ==
               {:error, :refused}
    end

    test "refuses a signature made as another device", %{device: device, private: private} do
      other = device("Another")
      {public, _} = key_pair()
      {:ok, _} = Phone.enrol(other, public)
      nonce = Phone.challenge()

      # This device's key, naming the other device: the other's key is
      # the one checked.
      assert Phone.authenticate(other.id, nonce, sign(private, other.id, nonce)) ==
               {:error, :refused}

      # A signature made for this device, offered as the other's.
      assert Phone.authenticate(other.id, nonce, sign(private, device.id, nonce)) ==
               {:error, :refused}
    end

    test "refuses what is not a signature, a device or text", %{device: device} do
      nonce = Phone.challenge()

      for signature <- ["", "AAAA", "not base64!", Base.encode64(:crypto.strong_rand_bytes(70))] do
        assert Phone.authenticate(device.id, nonce, signature) == {:error, :refused}
      end

      assert Phone.authenticate("no such device", nonce, "AAAA") == {:error, :refused}
      assert Phone.authenticate(Ecto.UUID.generate(), nonce, "AAAA") == {:error, :refused}
      assert Phone.authenticate(device.id, nonce, nil) == {:error, :refused}
      assert Phone.authenticate(nil, nonce, "AAAA") == {:error, :refused}
    end

    test "refuses a device that has been logged out", %{device: device, private: private} do
      Auth.revoke_device(device.id)
      nonce = Phone.challenge()

      assert Phone.authenticate(device.id, nonce, sign(private, device.id, nonce)) ==
               {:error, :refused}
    end

    test "refuses a key that was forgotten or replaced", %{device: device, private: private} do
      {public, newer} = key_pair()
      {:ok, _} = Phone.enrol(device, public)
      nonce = Phone.challenge()

      assert Phone.authenticate(device.id, nonce, sign(private, device.id, nonce)) ==
               {:error, :refused}

      assert {:ok, _} = Phone.authenticate(device.id, nonce, sign(newer, device.id, nonce))

      Phone.forget(device)

      assert Phone.authenticate(device.id, nonce, sign(newer, device.id, nonce)) ==
               {:error, :refused}
    end

    test "a challenge is new each time" do
      assert Phone.challenge() != Phone.challenge()
      assert byte_size(Base.url_decode64!(Phone.challenge(), padding: false)) == 32
    end
  end

  test "a key and a signature made by Java, as the app makes them, pass" do
    Repo.insert!(%Auth.Device{
      id: @java_device,
      name: "Joseph app on Android",
      token_hash: "none",
      method: "link"
    })

    Repo.insert!(%Phone.Key{device_id: @java_device, public_key: @java_public})

    assert Phone.signed(@java_device, @java_nonce) ==
             "joseph-app-auth-v1\n" <> @java_device <> "\n" <> @java_nonce

    assert {:ok, _key} = Phone.authenticate(@java_device, @java_nonce, @java_signature)

    assert Phone.authenticate(@java_device, @java_nonce <> "x", @java_signature) ==
             {:error, :refused}

    # The same key passes enrolment's own checks.
    assert {:ok, _key} = Phone.enrol(%Auth.Device{id: @java_device}, @java_public)
  end

  describe "connections" do
    test "a connection is counted while its process lives, and the times are kept" do
      device = device()
      {public, _private} = key_pair()
      {:ok, key} = Phone.enrol(device, public)
      Phone.subscribe()

      assert %{connected: false, connected_at: nil} = Phone.status(device.id)

      test = self()

      connection =
        spawn(fn ->
          Phone.connected(key, "0.2.0")
          send(test, :connected)

          receive do
            :close -> Phone.disconnected(device.id)
          end

          send(test, :closed)
        end)

      assert_receive :connected
      assert Phone.connected?(device.id)

      assert %{connected: true, connected_at: %DateTime{}, app_version: "0.2.0"} =
               Phone.status(device.id)

      assert Phone.statuses()[device.id].connected

      send(connection, :close)
      assert_receive :closed
      refute Phone.connected?(device.id)
      assert %{connected: false, disconnected_at: %DateTime{}} = Phone.status(device.id)
    end

    test "a newer connection tells the earlier one to go" do
      device = device()
      {public, _private} = key_pair()
      {:ok, key} = Phone.enrol(device, public)

      Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(device.id))
      Phone.connected(key)
      refute_receive {:phone, :replaced, _}, 20

      test = self()

      spawn(fn ->
        Phone.connected(key)
        send(test, {:second, self()})
        Process.sleep(:infinity)
      end)

      assert_receive {:second, second}
      assert_receive {:phone, :replaced, ^second}
    end

    test "current?/1 follows the key and the device" do
      device = device()
      {public, _private} = key_pair()
      {:ok, key} = Phone.enrol(device, public)
      assert Phone.current?(key)

      {other, _} = key_pair()
      {:ok, newer} = Phone.enrol(device, other)
      refute Phone.current?(key)
      assert Phone.current?(newer)

      Auth.revoke_device(device.id)
      refute Phone.current?(newer)
    end

    test "statuses/0 leaves out a device that has been logged out" do
      device = device()
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)
      assert Map.has_key?(Phone.statuses(), device.id)

      Auth.revoke_device(device.id)
      assert Phone.statuses() == %{}
    end
  end
end
