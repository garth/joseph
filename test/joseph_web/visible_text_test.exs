defmodule JosephWeb.VisibleTextTest do
  use ExUnit.Case, async: true

  alias JosephWeb.VisibleText

  defp marks(text) do
    for line <- VisibleText.lines(text), {:mark, _character, code, _name} <- line, do: code
  end

  test "plain text is left as it is, with a list for each line" do
    assert VisibleText.lines("a\n\n    b") == [[{:text, "a"}], [], [{:text, "    b"}]]
    assert VisibleText.lines("") == [[]]
    assert VisibleText.lines("a\n") == [[{:text, "a"}], []]
  end

  test "characters nobody would see are marked" do
    assert marks("a\u202Eb\u202Cc") == ["RLO", "PDF"]
    assert marks("a\r\e[2K") == ["CR", "ESC"]
    assert marks("a\u200Bb\u00A0c") == ["ZWSP", "NBSP"]
    assert [_] = marks("a\u2800b")
    assert [_] = marks("a\u{E0041}b")
    assert [_] = marks("a\0b")
  end

  test "emoji and other scripts are not marked" do
    for text <- ["👩‍👩‍👧 ok", "❤️", "naïve café", "привет", "日本語"] do
      assert %{hidden: 0} = text |> VisibleText.lines() |> VisibleText.count()
    end
  end

  test "long runs of spaces are pieces of their own, and so are spaces that end a line" do
    run = String.duplicate(" ", 60)

    assert [[{:text, "a"}, {:spaces, ^run, :inside}, {:text, "b"}]] =
             VisibleText.lines("a#{run}b")

    assert [[{:text, "a"}, {:spaces, "  ", :trailing}]] = VisibleText.lines("a  ")
    assert [[{:text, "        code"}]] = VisibleText.lines("        code")
  end

  test "a letter of another script inside a Latin word is marked" do
    line = "https://ex\u0430mple.com" |> VisibleText.lines() |> hd()
    assert {:lookalike, "\u0430", "Cyrillic"} in line
  end

  test "a masking marker is a piece of its own" do
    assert %{masked: 2} =
             "a [redacted] [private key redacted]" |> VisibleText.lines() |> VisibleText.count()
  end

  test "the pieces put together are the text, whatever is in it" do
    for text <- [
          "a\tb  \n\u202Ex\u0430y [redacted]\r\n\n  \n",
          String.duplicate(" ", 90) <> "x\u2028y\u200D",
          "👩‍👩‍👧\uFE0F\u200B"
        ] do
      assert text |> VisibleText.lines() |> VisibleText.source() == text
    end
  end
end
