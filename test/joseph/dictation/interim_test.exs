defmodule Joseph.Dictation.InterimTest do
  use ExUnit.Case, async: true

  alias Joseph.Dictation.Interim

  # Words a quarter of a second apart, from `start` seconds.
  defp words(text, start \\ 0.0) do
    text
    |> String.split()
    |> Enum.with_index()
    |> Enum.map(fn {word, i} ->
      %{text: word, start: start + i * 0.25, end: start + i * 0.25 + 0.2}
    end)
  end

  test "the first pass is all tentative" do
    state = Interim.update(Interim.new(), words("Ask Joseph to write."), 1.0)
    assert Interim.text(state) == %{stable: "", tentative: "Ask Joseph to write."}
  end

  test "words two passes in a row agree on are settled, and stay as they are" do
    state =
      Interim.new()
      |> Interim.update(words("Ask Joseph to write."), 1.0)
      |> Interim.update(words("Ask Joseph to run NixOS rebi-"), 2.0)

    assert Interim.text(state) == %{stable: "Ask Joseph to", tentative: "run NixOS rebi-"}

    # A later pass spells a settled word differently: what was shown stays.
    state = Interim.update(state, words("ask joseph, to run NixOS rebuild switch."), 3.0)

    assert Interim.text(state) == %{
             stable: "Ask Joseph to run NixOS",
             tentative: "rebuild switch."
           }
  end

  test "agreement ignores case and punctuation, and takes the newer spelling" do
    state =
      Interim.new()
      |> Interim.update(words("then check the live"), 1.0)
      |> Interim.update(words("Then check the Live,"), 2.0)

    assert Interim.text(state).stable == "Then check the Live,"
  end

  test "a pass that hears less takes the tentative words away, never the settled ones" do
    state =
      Interim.new()
      |> Interim.update(words("one two three"), 1.0)
      |> Interim.update(words("one two four"), 2.0)
      |> Interim.update([], 3.0)

    assert Interim.text(state) == %{stable: "one two", tentative: ""}
  end

  test "settled words heard differently by a later pass are found by the words, not the times" do
    state =
      Interim.new()
      |> Interim.update(words("Ask Joseph to run"), 1.0)
      |> Interim.update(words("Ask Joseph to run NixOS"), 2.0)

    assert Interim.text(state) == %{stable: "Ask Joseph to run", tentative: "NixOS"}
    # The window's audio holds the settled words, so the prompt does not.
    assert Interim.context(state) == ""

    # "run" heard as "ron", and every time moved by half a second.
    state =
      state
      |> Interim.update(words("Ask Joseph to ron NixOS rebuild", 0.5), 3.0)
      |> Interim.update(words("ask joseph to run NixOS rebuild switch", 0.5), 4.0)

    assert Interim.text(state) == %{
             stable: "Ask Joseph to run NixOS rebuild",
             tentative: "switch"
           }

    # A word the later pass leaves out, and one it adds.
    state =
      state
      |> Interim.update(words("Ask to run the NixOS rebuild switch then"), 5.0)
      |> Interim.update(words("Ask to run the NixOS rebuild switch then check"), 6.0)

    assert Interim.text(state) == %{
             stable: "Ask Joseph to run NixOS rebuild switch then",
             tentative: "check"
           }
  end

  test "a long window is cut after a sentence, and its words go into the prompt" do
    long = Enum.map_join(1..52, " ", &"w#{&1}") <> "."

    state =
      Interim.new()
      |> Interim.update(words(long), 13.0)
      |> Interim.update(words(long <> " more"), 13.5)

    # 52 words settled, the last ending at 51 * 0.25 + 0.2 = 12.95 s.
    assert_in_delta Interim.offset(state), 12.95, 0.001
    assert Interim.context(state) |> String.split() |> length() == 20
    assert Interim.context(state) |> String.ends_with?("w52.")

    # The next window: its times are from the new offset, and a word heard
    # again at the cut is not shown twice.
    state =
      state
      |> Interim.update(words("w52 more again"), 14.0)
      |> Interim.update(words("more again now"), 14.5)

    assert Interim.text(state) == %{stable: long <> " more again", tentative: "now"}
  end

  test "a long window is not cut inside a run of speech until it must be" do
    long = Enum.map_join(1..52, " ", &"w#{&1}")

    state =
      Interim.new()
      |> Interim.update(words(long), 13.0)
      |> Interim.update(words(long <> " more"), 13.5)

    assert Interim.offset(state) == 0.0

    state = Interim.update(state, words(long <> " more words"), 21.0)
    assert_in_delta Interim.offset(state), 13.2, 0.001
  end

  test "when nothing settles for twenty seconds the window moves on anyway" do
    state =
      Enum.reduce(1..21, Interim.new(), fn second, state ->
        Interim.update(
          state,
          words("pass #{second} " <> String.duplicate("x ", second)),
          second * 1.0
        )
      end)

    assert Interim.offset(state) > 0
    assert Interim.text(state).stable =~ "pass 21"
  end
end
