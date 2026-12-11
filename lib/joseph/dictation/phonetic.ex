defmodule Joseph.Dictation.Phonetic do
  @moduledoc """
  How alike two words are in spelling and in sound, for the glossary
  matcher (`Joseph.Dictation.Matcher`): Jaro–Winkler similarity, the
  Levenshtein distance and Metaphone codes. They follow the Python
  `jellyfish` library, which the matcher's thresholds were tuned with in
  the benchmark of 10 December 2026.

  The functions work on lists of characters (graphemes), and `squash/1`
  makes the form they are given: lower case, accents taken off, letters
  and digits only.
  """

  @doc "Lower case, with accents taken off and everything but letters and digits removed."
  def squash(text) do
    text
    |> unaccent()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]/u, "")
  end

  @doc "The text with its accents taken off: Glühwein is Gluhwein."
  def unaccent(text) do
    text
    |> :unicode.characters_to_nfkd_binary()
    |> String.replace(~r/\p{Mn}/u, "")
  end

  @doc "The Levenshtein distance between two strings."
  def levenshtein(same, same), do: 0

  def levenshtein(a, b) do
    a = String.graphemes(a)
    b = String.graphemes(b)

    first = Enum.to_list(0..length(b))

    a
    |> Enum.with_index(1)
    |> Enum.reduce(first, fn {ca, i}, previous ->
      {row, _} =
        b
        |> Enum.zip(Enum.zip(previous, tl(previous)))
        |> Enum.reduce({[i], i}, fn {cb, {diagonal, above}}, {row, left} ->
          cost = if ca == cb, do: 0, else: 1
          value = Enum.min([diagonal + cost, above + 1, left + 1])
          {[value | row], value}
        end)

      Enum.reverse(row)
    end)
    |> List.last()
  end

  @doc "The Jaro–Winkler similarity of two strings, from 0 to 1."
  def jaro_winkler(a, b) do
    s1 = a |> String.graphemes() |> List.to_tuple()
    s2 = b |> String.graphemes() |> List.to_tuple()
    l1 = tuple_size(s1)
    l2 = tuple_size(s2)

    if l1 == 0 or l2 == 0 do
      0.0
    else
      range = max(div(max(l1, l2), 2) - 1, 0)

      {flags1, flags2, common} =
        Enum.reduce(0..(l1 - 1), {%{}, %{}, 0}, fn i, {f1, f2, common} ->
          low = max(0, i - range)
          high = min(i + range, l2 - 1)

          match =
            if low <= high,
              do:
                Enum.find(low..high, &(not Map.has_key?(f2, &1) and elem(s2, &1) == elem(s1, i))),
              else: nil

          if match,
            do: {Map.put(f1, i, true), Map.put(f2, match, true), common + 1},
            else: {f1, f2, common}
        end)

      if common == 0 do
        0.0
      else
        matched1 = for i <- 0..(l1 - 1), Map.has_key?(flags1, i), do: elem(s1, i)
        matched2 = for j <- 0..(l2 - 1), Map.has_key?(flags2, j), do: elem(s2, j)
        transpositions = div(Enum.count(Enum.zip(matched1, matched2), fn {x, y} -> x != y end), 2)

        weight = (common / l1 + common / l2 + (common - transpositions) / common) / 3

        if weight > 0.7 do
          prefix =
            Enum.reduce_while(0..(min(min(l1, l2), 4) - 1)//1, 0, fn i, n ->
              if elem(s1, i) == elem(s2, i), do: {:cont, n + 1}, else: {:halt, n}
            end)

          weight + prefix * 0.1 * (1.0 - weight)
        else
          weight
        end
      end
    end
  end

  @doc """
  The Metaphone code of a word (Lawrence Philips' original rules, as
  `jellyfish.metaphone` has them), in capitals. Words that sound alike
  tend to share one: "Vulkan" and "vulcan" are both FLKN.
  """
  def metaphone(word) do
    s = word |> unaccent() |> String.downcase()

    s =
      if String.starts_with?(s, ["kn", "gn", "pn", "wr", "ae"]),
        do: String.slice(s, 1..-1//1),
        else: s

    s
    |> String.graphemes()
    |> List.to_tuple()
    |> code(0, [])
    |> Enum.reverse()
    |> Enum.join()
    |> String.upcase()
  end

  @vowels ~w(a e i o u)

  defp code(s, i, out) when i >= tuple_size(s), do: out

  defp code(s, i, out) do
    c = elem(s, i)
    next = at(s, i + 1)
    after_next = at(s, i + 2)
    previous = if i > 0, do: elem(s, i - 1), else: nil

    if c == next and c != "c" do
      code(s, i + 1, out)
    else
      {add, skip} = letter(c, next, after_next, previous, i, out)
      code(s, i + 1 + skip, Enum.reverse(add) ++ out)
    end
  end

  defp at(s, i) when i < tuple_size(s), do: elem(s, i)
  defp at(_s, _i), do: nil

  defp letter(c, _next, _after, previous, i, _out) when c in @vowels,
    do: if(i == 0 or previous == " ", do: {[c], 0}, else: {[], 0})

  # "mb" at the end of a word is "m".
  defp letter("b", nil, _after, "m", _i, _out), do: {[], 0}
  defp letter("b", _next, _after, _previous, _i, _out), do: {["b"], 0}

  defp letter("c", next, after_next, _previous, _i, _out) do
    cond do
      (next == "i" and after_next == "a") or next == "h" -> {["x"], 1}
      next in ~w(i e y) -> {["s"], 1}
      true -> {["k"], 0}
    end
  end

  defp letter("d", next, after_next, _previous, _i, _out) do
    if next == "g" and after_next in ~w(i e y), do: {["j"], 2}, else: {["t"], 0}
  end

  defp letter(c, _next, _after, _previous, _i, _out) when c in ~w(f j l m n r), do: {[c], 0}

  defp letter("g", next, after_next, _previous, _i, _out) do
    cond do
      next in ~w(i e y) -> {["j"], 0}
      next == "h" and after_next != nil and after_next not in @vowels -> {[], 1}
      true -> {["k"], 0}
    end
  end

  defp letter("h", next, _after, previous, i, _out) do
    if i == 0 or next in @vowels or previous not in @vowels, do: {["h"], 0}, else: {[], 0}
  end

  defp letter("k", _next, _after, previous, i, _out),
    do: if(i == 0 or previous != "c", do: {["k"], 0}, else: {[], 0})

  defp letter("p", "h", _after, _previous, _i, _out), do: {["f"], 1}
  defp letter("p", _next, _after, _previous, _i, _out), do: {["p"], 0}
  defp letter("q", _next, _after, _previous, _i, _out), do: {["k"], 0}

  defp letter("s", next, after_next, _previous, _i, _out) do
    cond do
      next == "h" -> {["x"], 1}
      next == "i" and after_next in ~w(o a) -> {["x"], 2}
      true -> {["s"], 0}
    end
  end

  defp letter("t", next, after_next, _previous, _i, _out) do
    cond do
      next == "i" and after_next in ~w(o a) -> {["x"], 0}
      next == "h" -> {["0"], 1}
      next != "c" or after_next != "h" -> {["t"], 0}
      true -> {[], 0}
    end
  end

  defp letter("v", _next, _after, _previous, _i, _out), do: {["f"], 0}

  defp letter("w", next, _after, _previous, i, _out) do
    cond do
      i == 0 and next == "h" -> {["w"], 1}
      next in @vowels -> {["w"], 0}
      true -> {[], 0}
    end
  end

  defp letter("x", next, after_next, _previous, 0, _out) do
    if next == "h" or (next == "i" and after_next in ~w(o a)), do: {["x"], 0}, else: {["s"], 0}
  end

  defp letter("x", _next, _after, _previous, _i, _out), do: {["k", "s"], 0}

  defp letter("y", next, _after, _previous, _i, _out),
    do: if(next in @vowels, do: {["y"], 0}, else: {[], 0})

  defp letter("z", _next, _after, _previous, _i, _out), do: {["s"], 0}

  defp letter(" ", _next, _after, _previous, _i, [last | _]) when last != " ", do: {[" "], 0}
  defp letter(_c, _next, _after, _previous, _i, _out), do: {[], 0}
end
