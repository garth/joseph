defmodule JosephWeb.DictationUnlockTest do
  @moduledoc """
  The nonce a dictation's final text carries when the phone's assistant
  gesture started it and the device's app can show that the phone is
  unlocked (`Joseph.Phone.Unlock`).
  """

  use Joseph.DataCase, async: false

  import Phoenix.ChannelTest
  import Joseph.DictationHelpers
  import Joseph.PhoneHelpers

  alias Joseph.Phone
  alias Joseph.Phone.Unlock
  alias JosephWeb.{DictationChannel, UserSocket}

  @endpoint JosephWeb.Endpoint

  setup do
    device = device("Test phone")
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)
    {unlock, private} = key_pair()
    enable_dictation(max_seconds: 5, correction: "off")
    {:ok, socket} = connect(UserSocket, %{})
    %{device: device, socket: socket, unlock: unlock, private: private}
  end

  # A dictation of half a second, stopped: the payload of its final text.
  defp dictate(socket, device, params) do
    params = Map.put(params, "token", DictationChannel.token(device.id))

    {:ok, _reply, channel} =
      subscribe_and_join(socket, DictationChannel, "dictation:#{Ecto.UUID.generate()}", params)

    frames = frames(tone(0.5))
    for frame <- frames, do: push(channel, "audio", {:binary, frame})
    ref = push(channel, "stop", %{"last" => length(frames) - 1})
    assert_reply ref, :ok
    assert_push "final", %{} = final, 2000
    final
  end

  test "the gesture's words come with a nonce the unlock key's signature is good for", %{
    socket: socket,
    device: device,
    unlock: unlock,
    private: private
  } do
    :ok = Phone.set_lock(device.id, unlock, true)
    whisper_says("send the report")

    assert %{text: "send the report", proof: nonce} = dictate(socket, device, %{"assist" => true})
    assert is_binary(nonce)

    proof = Jason.decode!(unlock_proof(private, nonce, "send the report"))
    assert :ok = Unlock.check(device.id, "send the report", proof)
  end

  test "a dictation the user started carries none, and leaves the gesture's alone", %{
    socket: socket,
    device: device,
    unlock: unlock,
    private: private
  } do
    :ok = Phone.set_lock(device.id, unlock, true)
    whisper_says("send the report")
    nonce = Unlock.issue(device.id)

    final = dictate(socket, device, %{})
    refute Map.has_key?(final, :proof)
    final = dictate(socket, device, %{"assist" => "true"})
    refute Map.has_key?(final, :proof)

    proof = Jason.decode!(unlock_proof(private, nonce, "send the report"))
    assert :ok = Unlock.check(device.id, "send the report", proof)
  end

  test "no words, no nonce", %{socket: socket, device: device, unlock: unlock} do
    :ok = Phone.set_lock(device.id, unlock, true)
    whisper_says("")

    final = dictate(socket, device, %{"assist" => true})
    assert final.text == ""
    refute Map.has_key?(final, :proof)
  end

  test "a device whose app gave no unlock key gets none", %{socket: socket, device: device} do
    whisper_says("send the report")

    final = dictate(socket, device, %{"assist" => true})
    refute Map.has_key?(final, :proof)
  end
end
