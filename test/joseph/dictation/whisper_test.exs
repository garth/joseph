defmodule Joseph.Dictation.WhisperTest do
  use ExUnit.Case, async: true

  alias Joseph.Dictation.Whisper

  test "Whisper's text becomes one line, without the markers for what is not speech" do
    assert Whisper.clean(" Ask Joseph.\n Then deploy.\n") == "Ask Joseph. Then deploy."
    assert Whisper.clean(" [BLANK_AUDIO]\n") == ""
    assert Whisper.clean("(music) Hello (Silence) there") == "Hello there"
  end

  describe "garbled/2" do
    test "passes speech, numbers and short exclamations" do
      pcm = :binary.copy(<<0, 0>>, 16_000 * 5)

      for text <- [
            "",
            "Ask Joseph to deploy the fable model.",
            "Ten billion is 10000000000.",
            "No, no, no. Not that one!",
            "Hmm...",
            "Glühwein, jalapeños and khal."
          ] do
        assert Whisper.garbled(text, pcm) == :ok, text
      end
    end

    test "refuses what a GPU gives when its numbers have gone wrong" do
      pcm = :binary.copy(<<0, 0>>, 16_000 * 5)
      assert Whisper.garbled("GGGGGGGGGGGGGGGG", pcm) == :broken
      assert Whisper.garbled("Ask Joseph GGGGGGGGGGGG", pcm) == :broken
      assert Whisper.garbled("!!!!!!!!", pcm) == :broken
      assert Whisper.garbled("! ? ! ? ! ? ! ?", pcm) == :broken
    end

    test "refuses text that loops or is longer than the audio could hold" do
      five = :binary.copy(<<0, 0>>, 16_000 * 5)
      one = :binary.copy(<<0, 0>>, 16_000)

      assert Whisper.garbled(String.duplicate("thank you ", 6), five) == :looping
      assert Whisper.garbled("so " <> String.duplicate("the end of the ", 6), five) == :looping
      assert Whisper.garbled(Enum.map_join(1..15, " ", &"word#{&1}"), one) == :looping
      assert Whisper.garbled(String.duplicate("thank you ", 5), five) == :ok
    end
  end

  # A text that looks broken has its audio sent again, inside the same turn
  # of the GPU's queue, which waits for as long as this.
  test "the longest a dictation can take covers both of its passes" do
    minute = :binary.copy(<<0, 0>>, 16_000 * 60)
    assert Whisper.timeout(minute) == 90_000
    assert Whisper.longest(minute) == 180_000
  end

  test "the WAV header describes 16 kHz mono 16-bit audio" do
    pcm = :binary.copy(<<1, 0>>, 16_000)

    assert <<"RIFF", 32_036::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
             16_000::little-32, 32_000::little-32, 2::little-16, 16::little-16, "data",
             32_000::little-32, ^pcm::binary>> = Whisper.wav(pcm)
  end

  test "a live pass's tokens become words, with their times, and markers go" do
    tokens = [
      %{text: " Ask", start: 0.0, end: 0.19},
      %{text: " NY", start: 1.07, end: 1.22},
      %{text: "X", start: 1.22, end: 1.25},
      %{text: "OS", start: 1.36, end: 1.43},
      %{text: ",", start: 1.43, end: 1.45},
      %{text: " [", start: 1.5, end: 1.5},
      %{text: "BLANK_AUDIO", start: 1.5, end: 1.6},
      %{text: "]", start: 1.6, end: 1.6},
      %{text: " switch.", start: 2.23, end: 2.64}
    ]

    assert Whisper.join_tokens(tokens) == [
             %{text: "Ask", start: 0.0, end: 0.19},
             %{text: "NYXOS,", start: 1.07, end: 1.45},
             %{text: "switch.", start: 2.23, end: 2.64}
           ]
  end
end
