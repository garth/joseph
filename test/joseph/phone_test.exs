defmodule Joseph.PhoneTest do
  use Joseph.DataCase

  import Joseph.DeviceHelpers
  import Joseph.PhoneHelpers

  alias Joseph.Auth
  alias Joseph.Phone

  # A key pair and a signature made by Java's own EC code, as the Android
  # app makes them: the public key from `PublicKey.getEncoded()` and the
  # signature from `Signature.getInstance("SHA256withECDSA")` over the
  # bytes `Phone.signed/2` gives for this origin and nonce. The app's own
  # tests check the same pair (`ProtocolTest.kt`).
  @java_origin "http://localhost:4002"
  @java_nonce "c2FtcGxlLW5vbmNlLWZvci10aGUtam9zZXBoLWFwcA"
  @java_public "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzsrbDvKCNjLQKUOKXgnDyK8K0xfFBJChscSX0l7jfY+hQ/EeHjHLq5i+gstOvUscAefXG9GTdmYnQ+47sJ8Oyw=="
  @java_signature "MEUCIQC/w4EDBRe/FAGwKraM/bQrI54+/i6+jhPCclcUARDaoQIga/rgtGrVZB37JCCbjGtF1YPc1sCpudfOkk3GDk6Rozo="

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

    test "a key is one device's: another device cannot take it" do
      device = device()
      other = device("Another")
      {public, private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)

      assert Phone.enrol(other, public) == {:error, :key_in_use}
      assert Phone.status(other.id) == nil

      # The app still connects as the device it was enrolled for.
      nonce = Phone.challenge()
      assert {:ok, key} = Phone.authenticate(public, origin(), nonce, sign(private, nonce))
      assert key.device_id == device.id

      # The same device may give its own key again.
      assert {:ok, _key} = Phone.enrol(device, public)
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

  describe "authenticate/4" do
    setup do
      device = device()
      {public, private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)
      %{device: device, public: public, private: private}
    end

    test "takes the key's signature over the challenge, and finds the device from the key", %{
      device: device,
      public: public,
      private: private
    } do
      nonce = Phone.challenge()
      assert {:ok, key} = Phone.authenticate(public, origin(), nonce, sign(private, nonce))
      assert key.device_id == device.id
    end

    test "takes the key however its Base64 is written", %{public: public, private: private} do
      nonce = Phone.challenge()
      unpadded = String.trim_trailing(public, "=")
      refute unpadded == public

      assert {:ok, _key} =
               Phone.authenticate(
                 Base.encode64(Base.decode64!(public)),
                 origin(),
                 nonce,
                 sign(private, nonce)
               )

      # What is not Base64 as the server reads it is no key.
      assert Phone.authenticate(unpadded, origin(), nonce, sign(private, nonce)) ==
               {:error, :refused}
    end

    test "refuses a signature over another challenge", %{public: public, private: private} do
      signature = sign(private, Phone.challenge())

      assert Phone.authenticate(public, origin(), Phone.challenge(), signature) ==
               {:error, :refused}
    end

    test "refuses another key's signature", %{public: public} do
      {_public, other} = key_pair()
      nonce = Phone.challenge()
      assert Phone.authenticate(public, origin(), nonce, sign(other, nonce)) == {:error, :refused}
    end

    test "refuses a key that is not enrolled, whatever it signs", %{private: private} do
      {stranger, stranger_private} = key_pair()
      nonce = Phone.challenge()

      assert Phone.authenticate(stranger, origin(), nonce, sign(stranger_private, nonce)) ==
               {:error, :refused}

      # An enrolled key's signature does not vouch for another key.
      assert Phone.authenticate(stranger, origin(), nonce, sign(private, nonce)) ==
               {:error, :refused}
    end

    test "an answer made for another server is no answer here", %{
      public: public,
      private: private
    } do
      nonce = Phone.challenge()
      elsewhere = "https://elsewhere.example"

      # Signed for another origin and offered as this one's.
      assert Phone.authenticate(public, origin(), nonce, sign(private, nonce, elsewhere)) ==
               {:error, :refused}

      # Signed for another origin and offered as that origin's, which is
      # not one of this server's.
      assert Phone.authenticate(public, elsewhere, nonce, sign(private, nonce, elsewhere)) ==
               {:error, :refused}

      # The port and the scheme are part of it.
      for near <- ["http://localhost:4003", "https://localhost:4002", "http://localhost"] do
        assert Phone.authenticate(public, near, nonce, sign(private, nonce, near)) ==
                 {:error, :refused}
      end
    end

    test "an origin the server is configured with besides its own is taken", %{
      public: public,
      private: private
    } do
      before = Application.get_env(:joseph, :origins)
      Application.put_env(:joseph, :origins, ["https://joseph.example"])

      on_exit(fn ->
        if before,
          do: Application.put_env(:joseph, :origins, before),
          else: Application.delete_env(:joseph, :origins)
      end)

      nonce = Phone.challenge()
      other = "https://joseph.example"
      assert {:ok, _key} = Phone.authenticate(public, other, nonce, sign(private, nonce, other))
    end

    test "refuses what is not a signature, a key or text", %{public: public} do
      nonce = Phone.challenge()

      for signature <- ["", "AAAA", "not base64!", Base.encode64(:crypto.strong_rand_bytes(70))] do
        assert Phone.authenticate(public, origin(), nonce, signature) == {:error, :refused}
      end

      assert Phone.authenticate("no such key", origin(), nonce, "AAAA") == {:error, :refused}
      assert Phone.authenticate(public, origin(), nonce, nil) == {:error, :refused}
      assert Phone.authenticate(nil, origin(), nonce, "AAAA") == {:error, :refused}
      assert Phone.authenticate(public, nil, nonce, "AAAA") == {:error, :refused}
    end

    test "refuses a device that has been logged out", %{
      device: device,
      public: public,
      private: private
    } do
      Auth.revoke_device(device.id)
      nonce = Phone.challenge()

      assert Phone.authenticate(public, origin(), nonce, sign(private, nonce)) ==
               {:error, :refused}
    end

    test "refuses a device that was not used for 30 days", %{
      device: device,
      public: public,
      private: private
    } do
      almost_unused(device)
      nonce = Phone.challenge()
      assert {:ok, key} = Phone.authenticate(public, origin(), nonce, sign(private, nonce))
      assert Phone.current?(key)
      assert Map.has_key?(Phone.statuses(), device.id)

      unused(device)
      nonce = Phone.challenge()

      assert Phone.authenticate(public, origin(), nonce, sign(private, nonce)) ==
               {:error, :refused}

      refute Phone.current?(key)
      refute Map.has_key?(Phone.statuses(), device.id)
    end

    test "refuses a key that was forgotten or replaced", %{
      device: device,
      public: public,
      private: private
    } do
      {newer_public, newer} = key_pair()
      {:ok, _} = Phone.enrol(device, newer_public)
      nonce = Phone.challenge()

      assert Phone.authenticate(public, origin(), nonce, sign(private, nonce)) ==
               {:error, :refused}

      assert {:ok, _} = Phone.authenticate(newer_public, origin(), nonce, sign(newer, nonce))

      Phone.forget(device)

      assert Phone.authenticate(newer_public, origin(), nonce, sign(newer, nonce)) ==
               {:error, :refused}
    end

    test "a challenge is new each time" do
      assert Phone.challenge() != Phone.challenge()
      assert byte_size(Base.url_decode64!(Phone.challenge(), padding: false)) == 32
    end
  end

  test "a key and a signature made by Java, as the app makes them, pass" do
    assert @java_origin == origin()
    device = device()
    assert {:ok, _key} = Phone.enrol(device, @java_public)

    assert Phone.signed(@java_origin, @java_nonce) ==
             "joseph-app-auth-v1\n" <> @java_origin <> "\n" <> @java_nonce

    assert {:ok, key} =
             Phone.authenticate(@java_public, @java_origin, @java_nonce, @java_signature)

    assert key.device_id == device.id

    assert Phone.authenticate(@java_public, @java_origin, @java_nonce <> "x", @java_signature) ==
             {:error, :refused}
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

    test "each connection has a higher number than the one before, and tells the others" do
      device = device()
      {public, _private} = key_pair()
      {:ok, key} = Phone.enrol(device, public)

      Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(device.id))
      first = Phone.connected(key)
      refute_receive {:phone, :replaced, _}, 20

      test = self()

      spawn(fn ->
        send(test, {:second, Phone.connected(key)})
        Process.sleep(:infinity)
      end)

      assert_receive {:second, second}
      assert second > first
      assert_receive {:phone, :replaced, ^second}
    end

    test "current?/1 follows the key and the device" do
      device = device()
      {public, _private} = key_pair()
      {:ok, key} = Phone.enrol(device, public)
      assert Phone.current?(key) == true

      {other, _} = key_pair()
      {:ok, newer} = Phone.enrol(device, other)
      assert Phone.current?(key) == false
      assert Phone.current?(newer) == true

      Auth.revoke_device(device.id)
      assert Phone.current?(newer) == false
    end

    test "statuses/0 leaves out a device that has been logged out" do
      device = device()
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)
      assert Map.has_key?(Phone.statuses(), device.id)

      Auth.revoke_device(device.id)
      assert Phone.statuses() == %{}
    end

    test "only so many connections may wait to say who they are" do
      test = self()

      waiters =
        for _ <- 1..3 do
          spawn(fn ->
            send(test, {:waiting, Phone.waiting(3)})

            receive do
              :answer -> Phone.answered()
            end

            send(test, :answered)
            Process.sleep(:infinity)
          end)
        end

      on_exit(fn -> Enum.each(waiters, &Process.exit(&1, :kill)) end)

      for _ <- waiters, do: assert_receive({:waiting, :ok})
      assert Phone.waiting(3) == {:error, :busy}

      # One that has answered no longer counts, and neither does one
      # whose process has gone.
      send(hd(waiters), :answer)
      assert_receive :answered
      assert Phone.waiting(3) == :ok
      Phone.answered()

      Process.exit(List.last(waiters), :kill)
      Process.sleep(20)
      assert Phone.waiting(3) == :ok
    end
  end
end
