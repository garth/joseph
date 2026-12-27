defmodule JosephWeb.VisibleText do
  @moduledoc """
  Text from an agent, cut into pieces so that a page can show every
  character of it. A person who approves a command has to see what they
  approve, and some characters show nothing, or make the browser show the
  others in another order: control characters, marks that turn the
  direction of writing round, characters with no width, spaces that are
  not the ordinary one, and spaces at a line's end or in a long run.

  `lines/1` gives the lines of a text, each a list of pieces. A piece is
  one of

    * `{:text, text}`: shown as it is
    * `{:spaces, text, place}`: spaces and tabs that would not be noticed,
      `place` being `:trailing`, `:leading` or `:inside`
    * `{:mark, character, code, name}`: a character that shows nothing or
      misleads, with a short code (`"ESC"`, `"U+2065"`) and its name in words
    * `{:lookalike, letter, script}`: a letter of another alphabet inside
      a word of Latin ones, such as a Cyrillic а
    * `{:masked, marker}`: a marker that Joseph's masking writes in place
      of a secret, such as `[redacted]`

  Joined again with `source/1`, the pieces are the text. Nothing is left
  out or changed. An emoji that is put together with joiners stays whole.
  """

  # A run of spaces this long inside a line is marked. Shorter ones are in
  # every table and aligned comment.
  @run 8
  # Indentation deeper than this may have pushed a command out of sight.
  @indent 40

  @names %{
    0x00 => {"NUL", "null character"},
    0x07 => {"BEL", "bell character"},
    0x08 => {"BS", "backspace"},
    0x0B => {"VT", "vertical tab"},
    0x0C => {"FF", "form feed"},
    0x0D => {"CR", "carriage return"},
    0x1B => {"ESC", "escape character"},
    0x7F => {"DEL", "delete character"},
    0x85 => {"NEL", "next line character"},
    0xA0 => {"NBSP", "no-break space"},
    0xAD => {"SHY", "soft hyphen"},
    0x034F => {"CGJ", "combining grapheme joiner"},
    0x061C => {"ALM", "Arabic letter mark"},
    0x200B => {"ZWSP", "zero-width space"},
    0x200C => {"ZWNJ", "zero-width non-joiner"},
    0x200D => {"ZWJ", "zero-width joiner"},
    0x200E => {"LRM", "left-to-right mark"},
    0x200F => {"RLM", "right-to-left mark"},
    0x2028 => {"LS", "line separator"},
    0x2029 => {"PS", "paragraph separator"},
    0x202A => {"LRE", "left-to-right embedding"},
    0x202B => {"RLE", "right-to-left embedding"},
    0x202C => {"PDF", "end of direction change"},
    0x202D => {"LRO", "left-to-right override"},
    0x202E => {"RLO", "right-to-left override"},
    0x202F => {"NNBSP", "narrow no-break space"},
    0x2060 => {"WJ", "word joiner"},
    0x2066 => {"LRI", "left-to-right isolate"},
    0x2067 => {"RLI", "right-to-left isolate"},
    0x2068 => {"FSI", "first strong isolate"},
    0x2069 => {"PDI", "end of direction isolate"},
    0x3000 => {"IDSP", "ideographic space"},
    0xFEFF => {"BOM", "byte order mark"}
  }

  @pictures "\\x{231A}-\\x{23FF}\\x{25A0}-\\x{27BF}\\x{2900}-\\x{297F}\\x{2B00}-\\x{2BFF}\\x{1F000}-\\x{1FAFF}"

  @other "[\\p{Cyrillic}\\p{Greek}\\p{Armenian}\\p{Cherokee}]"

  # Built when it is first used: a compiled regex cannot be kept in a
  # module attribute.
  defp pieces do
    markers = Enum.map_join(Joseph.Secrets.Scanner.markers(), "|", &Regex.escape/1)

    source =
      Enum.join(
        [
          # An emoji, with its tone, its variation selector and what it is
          # joined to; and a sign or a digit drawn as a picture.
          "(?<plain>[#{@pictures}]#{joined()}(?:\\x{200D}[#{@pictures}\\x{2640}\\x{2642}]#{joined()})*" <>
            "|[0-9#*\\x{A9}\\x{AE}\\x{203C}\\x{2049}\\x{2100}-\\x{27FF}\\x{2900}-\\x{2BFF}\\x{3030}-\\x{3299}]\\x{FE0F}\\x{20E3}?)",
          "(?<masked>#{markers})",
          "(?<trailing>[ \\t]+\\z)",
          "(?<leading>\\A[ \\t]{#{@indent + 1},})",
          "(?<inside>(?<=[^ \\t])[ \\t]{#{@run},})",
          # Controls (the tab is not one here), format characters, private
          # and unassigned ones, separators, spaces that are not U+0020,
          # and the letters and marks that are drawn as nothing.
          "(?<mark>(?!\\t)[\\p{Cc}\\p{Cf}\\p{Co}\\p{Cn}\\p{Zl}\\p{Zp}]|(?! )\\p{Zs}" <>
            "|[\\x{034F}\\x{115F}\\x{1160}\\x{17B4}\\x{17B5}\\x{180B}-\\x{180F}\\x{2800}\\x{3164}" <>
            "\\x{FE00}-\\x{FE0F}\\x{FFA0}\\x{E0100}-\\x{E01EF}])",
          # A whole word that mixes Latin letters with another alphabet's.
          "(?<mixed>(?<!\\p{L})(?=\\p{L}*\\p{Latin})(?=\\p{L}*#{@other})\\p{L}+)"
        ],
        "|"
      )

    Regex.compile!(source, "u")
  end

  defp joined, do: "[\\x{1F3FB}-\\x{1F3FF}]?\\x{FE0F}?"

  @groups ~w(plain masked trailing leading inside mark mixed)a

  @doc "The lines of `text`, each a list of pieces. An empty line is `[]`."
  def lines(text) when is_binary(text) do
    regex = pieces()

    text
    |> String.replace_invalid()
    |> String.split("\n")
    |> Enum.map(&line(&1, regex))
  end

  # Most lines are plain printable ASCII, with nothing in them to mark.
  defp line("", _regex), do: []

  defp line(line, regex) do
    if plain?(line), do: [{:text, line}], else: scan(line, regex)
  end

  defp plain?(line) do
    ascii?(line) and not String.ends_with?(line, [" ", "\t"]) and
      not String.contains?(line, [
        String.duplicate(" ", @run),
        "\t" | Joseph.Secrets.Scanner.markers()
      ])
  end

  defp ascii?(<<c, rest::binary>>) when c in 0x20..0x7E or c == ?\t, do: ascii?(rest)
  defp ascii?(<<>>), do: true
  defp ascii?(_other), do: false

  defp scan(line, regex) do
    found = Regex.scan(regex, line, return: :index, capture: @groups)

    {pieces, at} =
      Enum.reduce(found, {[], 0}, fn groups, {pieces, at} ->
        {kind, {from, length}} =
          @groups
          |> Enum.zip(groups)
          |> Enum.find(fn {_kind, {from, _length}} -> from >= 0 end)

        before = binary_part(line, at, from - at)
        found = kind |> pieces(binary_part(line, from, length)) |> Enum.reverse()
        {found ++ text(before, pieces), from + length}
      end)

    binary_part(line, at, byte_size(line) - at)
    |> text(pieces)
    |> Enum.reverse()
    |> join()
  end

  defp text("", pieces), do: pieces
  defp text(text, pieces), do: [{:text, text} | pieces]

  # Neighbouring pieces of plain text (an emoji and the words round it)
  # are one.
  defp join([{:text, a}, {:text, b} | rest]), do: join([{:text, a <> b} | rest])
  defp join([piece | rest]), do: [piece | join(rest)]
  defp join([]), do: []

  defp pieces(:plain, text), do: [{:text, text}]
  defp pieces(:masked, text), do: [{:masked, text}]

  defp pieces(place, text) when place in [:trailing, :leading, :inside],
    do: [{:spaces, text, place}]

  defp pieces(:mixed, word) do
    for letter <- String.graphemes(word) do
      case script(letter) do
        nil -> {:text, letter}
        script -> {:lookalike, letter, script}
      end
    end
  end

  defp pieces(:mark, <<char::utf8>> = character) do
    code = code(char)

    case @names do
      %{^char => {short, name}} -> [{:mark, character, short, "#{name}, #{code}"}]
      _ -> [{:mark, character, code, "#{kind(char)}, #{code}"}]
    end
  end

  defp code(char), do: "U+" <> (char |> Integer.to_string(16) |> String.pad_leading(4, "0"))

  defp kind(char) do
    cond do
      char < 0x20 or char in 0x80..0x9F -> "control character"
      Regex.match?(~r/\p{Zs}/u, <<char::utf8>>) -> "unusual space"
      Regex.match?(~r/\p{Co}|\p{Cn}/u, <<char::utf8>>) -> "character with no agreed meaning"
      true -> "invisible character"
    end
  end

  defp script(letter) do
    cond do
      letter =~ ~r/\p{Cyrillic}/u -> "Cyrillic"
      letter =~ ~r/\p{Greek}/u -> "Greek"
      letter =~ ~r/\p{Armenian}/u -> "Armenian"
      letter =~ ~r/\p{Cherokee}/u -> "Cherokee"
      true -> nil
    end
  end

  @doc "The text that `lines` came from."
  def source(lines) do
    Enum.map_join(lines, "\n", fn line ->
      Enum.map_join(line, "", &elem(&1, 1))
    end)
  end

  @doc """
  How many things in `lines` a reader could have missed or misread, and
  the number of masking markers: `%{hidden: n, masked: n}`. Each mark,
  each look-alike letter and each marked run of spaces counts once.
  """
  def count(lines) do
    Enum.reduce(lines, %{hidden: 0, masked: 0}, fn line, counts ->
      Enum.reduce(line, counts, fn
        {:text, _}, counts -> counts
        {:masked, _}, counts -> %{counts | masked: counts.masked + 1}
        _piece, counts -> %{counts | hidden: counts.hidden + 1}
      end)
    end)
  end
end
