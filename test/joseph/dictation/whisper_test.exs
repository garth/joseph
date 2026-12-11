defmodule Joseph.Dictation.WhisperTest do
  use ExUnit.Case, async: true

  alias Joseph.Dictation.Whisper

  test "Whisper's text becomes one line, without the markers for what is not speech" do
    assert Whisper.clean(" Ask Joseph.\n Then deploy.\n") == "Ask Joseph. Then deploy."
    assert Whisper.clean(" [BLANK_AUDIO]\n") == ""
    assert Whisper.clean("(music) Hello (Silence) there") == "Hello there"
  end

  test "the WAV header describes 16 kHz mono 16-bit audio" do
    pcm = :binary.copy(<<1, 0>>, 16_000)

    assert <<"RIFF", 32_036::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
             16_000::little-32, 32_000::little-32, 2::little-16, 16::little-16, "data",
             32_000::little-32, ^pcm::binary>> = Whisper.wav(pcm)
  end
end
