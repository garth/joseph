defmodule Joseph.Phone.UnlockTest do
  @moduledoc """
  The proof that the phone was unlocked when its assistant gesture sent
  a message: the unlock key the app gives, the nonce and the signature.
  """

  use Joseph.DataCase, async: false

  import Joseph.DeviceHelpers
  import Joseph.PhoneHelpers

  alias Joseph.Phone
  alias Joseph.Phone.Unlock

  setup do
    device = device()
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public, "0.4.0")
    {unlock, private} = key_pair()
    %{device: device, connection: public, unlock: unlock, private: private}
  end

  defp proof(private, nonce, text, origin \\ origin()),
    do: Jason.decode!(unlock_proof(private, nonce, text, origin))

  describe "set_lock/3" do
    test "keeps the app's unlock key and what it says of the lock", %{device: device, unlock: key} do
      Phone.subscribe()
      assert Phone.status(device.id).unlock == false
      assert Phone.status(device.id).lock_secure == nil

      assert :ok = Phone.set_lock(device.id, key, true)
      id = device.id
      assert_receive {:phone_changed, ^id}
      assert %{unlock: true, lock_secure: true} = Phone.status(device.id)
      assert {:ok, ^key} = Phone.unlock_key(device.id)

      # The same again is no change.
      assert :ok = Phone.set_lock(device.id, key, true)
      refute_receive {:phone_changed, ^id}, 50
    end

    test "refuses what is no P-256 key, and the connection's own key", %{
      device: device,
      connection: connection
    } do
      off_curve = Base.encode64(<<4, 1::256, 1::256>>)

      for key <- ["", "not base64", Base.encode64("short"), off_curve, connection, 7] do
        assert {:error, :invalid_key} = Phone.set_lock(device.id, key, true)
      end

      assert {:ok, nil} = Phone.unlock_key(device.id)
      assert Phone.status(device.id).lock_secure == nil
    end

    test "takes what is said of the lock with a refused key, once it has a good one", %{
      device: device,
      unlock: key
    } do
      :ok = Phone.set_lock(device.id, key, true)
      assert {:error, :invalid_key} = Phone.set_lock(device.id, "not base64", false)
      assert {:ok, ^key} = Phone.unlock_key(device.id)
      assert Phone.status(device.id).lock_secure == false
    end

    test "is refused for a device with no app" do
      {key, _private} = key_pair()
      assert {:error, :not_enrolled} = Phone.set_lock(device("A browser").id, key, true)
    end

    test "cannot take the key away again", %{device: device, unlock: key} do
      :ok = Phone.set_lock(device.id, key, true)
      assert :ok = Phone.set_lock(device.id, nil, false)
      assert {:ok, ^key} = Phone.unlock_key(device.id)
      assert Phone.status(device.id).lock_secure == false
    end

    test "a new connection key starts without one", %{device: device, unlock: key} do
      :ok = Phone.set_lock(device.id, key, true)
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public, "0.4.0")

      assert {:ok, nil} = Phone.unlock_key(device.id)
      assert %{unlock: false, lock_secure: nil} = Phone.status(device.id)
    end

    test "the same connection key enrolled again keeps it", %{
      device: device,
      connection: connection,
      unlock: key
    } do
      :ok = Phone.set_lock(device.id, key, true)
      {:ok, _key} = Phone.enrol(device, connection, "0.5.0")

      assert {:ok, ^key} = Phone.unlock_key(device.id)
      assert %{unlock: true, lock_secure: true} = Phone.status(device.id)
      assert {:error, :missing} = Unlock.check(device.id, "Hello", nil)
    end

    test "an app that says how the lock stands sends nothing before it has", %{device: device} do
      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public, "0.5.0")

      assert Unlock.required?(device.id) == :unknown
      assert Unlock.issue(device.id) == nil
      assert {:error, :unsaid} = Unlock.check(device.id, "Hello", nil)

      # Android 14 and earlier give no key.
      :ok = Phone.set_lock(device.id, nil, true)
      assert :ok = Unlock.check(device.id, "Hello", nil)
    end

    test "an app from before the unlock key is not waited for", %{device: device} do
      for version <- ["0.4.0", "0.4.9-dev"] do
        {public, _private} = key_pair()
        {:ok, _key} = Phone.enrol(device, public, version)
        assert :ok = Unlock.check(device.id, "Hello", nil)
      end
    end

    test "an app that gives no version, or none that can be read, is waited for", %{
      device: device
    } do
      for version <- [nil, "nonsense"] do
        {public, _private} = key_pair()
        {:ok, _key} = Phone.enrol(device, public, version)
        assert {:error, :unsaid} = Unlock.check(device.id, "Hello", nil)
      end
    end

    test "a revoked device has no unlock key", %{device: device, unlock: key} do
      :ok = Phone.set_lock(device.id, key, true)
      Joseph.Auth.revoke_device(device.id)
      assert {:ok, nil} = Phone.unlock_key(device.id)
    end

    test "nor has one that was not used for 30 days", %{device: device, unlock: key} do
      :ok = Phone.set_lock(device.id, key, true)
      almost_unused(device)
      assert {:ok, ^key} = Phone.unlock_key(device.id)
      unused(device)
      assert {:ok, nil} = Phone.unlock_key(device.id)
    end
  end

  describe "signed/3" do
    # The Android app's tests hold the same bytes (ProtocolTest).
    test "is the fixed form both sides build" do
      assert Unlock.signed("https://joseph.example", "bm9uY2U", "Send the report\nto Dana, café.") ==
               "joseph-unlock-v1\nhttps://joseph.example\nbm9uY2U\n" <>
                 "mh+M2uU+lHLlkKo08SbuBjtJoEueUjou2CI3NDFcki4="
    end

    test "is nothing the connection's challenge could be" do
      refute String.starts_with?(Unlock.signed("o", "n", "t"), Phone.signed("o", "n"))
    end
  end

  # The page signs the words as `spoken` in assets/js/assist.js trims
  # them, and assets/test/assist.test.mjs has the same list.
  test "a message is trimmed of the white space the page trims" do
    trimmed =
      for code <- 0..0xFFFF,
          code not in 0xD800..0xDFFF,
          String.trim(<<code::utf8>>) == "",
          do: code

    assert trimmed ==
             Enum.to_list(9..13) ++
               [32, 133, 160, 5760] ++
               Enum.to_list(8192..8202) ++ [8232, 8233, 8239, 8287, 12288]
  end

  describe "a device whose app gave no unlock key" do
    test "is asked for nothing", %{device: device} do
      assert Unlock.required?(device.id) == false
      assert Unlock.issue(device.id) == nil
      assert :ok = Unlock.check(device.id, "Hello", nil)
      assert :ok = Unlock.check(device("A browser").id, "Hello", nil)
    end
  end

  describe "check/3" do
    setup %{device: device, unlock: key} do
      :ok = Phone.set_lock(device.id, key, true)
      :ok
    end

    test "passes the unlock key's signature over the nonce and the words", %{
      device: device,
      private: private
    } do
      assert Unlock.required?(device.id) == true
      nonce = Unlock.issue(device.id)
      assert byte_size(nonce) >= 43

      assert :ok = Unlock.check(device.id, "Send it", proof(private, nonce, "Send it"))
    end

    test "refuses a send with no proof, or half of one", %{device: device, private: private} do
      nonce = Unlock.issue(device.id)
      whole = proof(private, nonce, "Send it")

      assert {:error, :missing} = Unlock.check(device.id, "Send it", nil)
      assert {:error, :missing} = Unlock.check(device.id, "Send it", %{})
      assert {:error, :missing} = Unlock.check(device.id, "Send it", Map.delete(whole, "nonce"))
      assert {:error, :missing} = Unlock.check(device.id, "Send it", %{whole | "signature" => 1})

      # None of those spent the nonce.
      assert :ok = Unlock.check(device.id, "Send it", whole)
    end

    test "a nonce is good once", %{device: device, private: private} do
      nonce = Unlock.issue(device.id)
      proof = proof(private, nonce, "Send it")

      assert :ok = Unlock.check(device.id, "Send it", proof)
      assert {:error, :stale} = Unlock.check(device.id, "Send it", proof)
    end

    test "a failed check spends the nonce too", %{device: device, private: private} do
      nonce = Unlock.issue(device.id)

      assert {:error, :signature} =
               Unlock.check(device.id, "Other words", proof(private, nonce, "Send it"))

      assert {:error, :stale} =
               Unlock.check(device.id, "Send it", proof(private, nonce, "Send it"))
    end

    test "refuses a nonce that was never given, and one given to another device", %{
      device: device,
      private: private
    } do
      assert {:error, :stale} =
               Unlock.check(device.id, "Send it", proof(private, "made-up", "Send it"))

      other = device("Another phone")
      {public, _} = key_pair()
      {:ok, _key} = Phone.enrol(other, public)
      {other_key, other_private} = key_pair()
      :ok = Phone.set_lock(other.id, other_key, true)
      theirs = Unlock.issue(other.id)

      assert {:error, :stale} =
               Unlock.check(device.id, "Send it", proof(private, theirs, "Send it"))

      # And the other phone's nonce is still its own.
      assert :ok = Unlock.check(other.id, "Send it", proof(other_private, theirs, "Send it"))
    end

    test "a new nonce replaces the one before", %{device: device, private: private} do
      first = Unlock.issue(device.id)
      second = Unlock.issue(device.id)

      assert {:error, :stale} =
               Unlock.check(device.id, "Send it", proof(private, first, "Send it"))

      assert :ok = Unlock.check(device.id, "Send it", proof(private, second, "Send it"))
    end

    test "a nonce runs out", %{device: device, private: private} do
      now = System.monotonic_time(:millisecond)
      nonce = Unlock.issue(device.id, now)
      proof = proof(private, nonce, "Send it")

      assert {:error, :stale} = Unlock.check(device.id, "Send it", proof, now + :timer.minutes(5))

      nonce = Unlock.issue(device.id, now)
      proof = proof(private, nonce, "Send it")
      assert :ok = Unlock.check(device.id, "Send it", proof, now + :timer.minutes(5) - 1)
    end

    test "refuses other words than the signed ones", %{device: device, private: private} do
      nonce = Unlock.issue(device.id)

      assert {:error, :signature} =
               Unlock.check(device.id, "Send it to everyone", proof(private, nonce, "Send it"))
    end

    test "refuses another key's signature, the connection key's included", %{device: device} do
      {_public, stranger} = key_pair()
      nonce = Unlock.issue(device.id)

      assert {:error, :signature} =
               Unlock.check(device.id, "Send it", proof(stranger, nonce, "Send it"))
    end

    test "refuses a signature made for another server", %{device: device, private: private} do
      nonce = Unlock.issue(device.id)

      assert {:error, :origin} =
               Unlock.check(
                 device.id,
                 "Send it",
                 proof(private, nonce, "Send it", "https://elsewhere.example")
               )
    end

    test "refuses a signature that is not one", %{device: device, private: private} do
      for signature <- ["", "not base64!", Base.encode64("nonsense")] do
        nonce = Unlock.issue(device.id)
        proof = %{proof(private, nonce, "Send it") | "signature" => signature}
        assert {:error, :signature} = Unlock.check(device.id, "Send it", proof)
      end
    end

    test "refuses the connection's answer to a challenge passed off as a proof", %{device: device} do
      # A signature over the connection's form, even by the unlock key,
      # is none over this one's.
      {key, private} = key_pair()
      :ok = Phone.set_lock(device.id, key, true)
      nonce = Unlock.issue(device.id)
      proof = %{"nonce" => nonce, "origin" => origin(), "signature" => sign(private, nonce)}

      assert {:error, :signature} = Unlock.check(device.id, "Send it", proof)
    end

    test "fails closed when the nonce store is down", %{device: device, private: private} do
      nonce = Unlock.issue(device.id)
      :ok = Supervisor.terminate_child(Joseph.Supervisor, Unlock)
      on_exit(fn -> Supervisor.restart_child(Joseph.Supervisor, Unlock) end)

      assert Unlock.issue(device.id) == nil

      assert {:error, :unavailable} =
               Unlock.check(device.id, "Send it", proof(private, nonce, "Send it"))

      # It comes back with nothing pending, so an old nonce stays refused.
      {:ok, _pid} = Supervisor.restart_child(Joseph.Supervisor, Unlock)

      assert {:error, :stale} =
               Unlock.check(device.id, "Send it", proof(private, nonce, "Send it"))
    end
  end
end
