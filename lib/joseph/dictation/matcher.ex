defmodule Joseph.Dictation.Matcher do
  @moduledoc """
  The glossary matcher: finds the words in a transcript that are probably
  a glossary term misheard, by spelling and by sound. It compares every
  span of one to three words with each term.

  `correct/2` gives the matches it is sure of, which are applied as they
  are:

    * the same letters once spaces, case, punctuation and accents are
      left aside ("live view", "tail net", "jalapenos"), except a single
      word that differs from the term only in capitals ("fable" against
      Fable), which needs judgement;
    * close spelling and sound: Jaro–Winkler 0.9 or more, with an edit
      distance of at most two or the same Metaphone code ("Glühwei",
      "beat root"), but never a common English word, and never a span that
      starts or ends with a word such as "a", "my" or "to".

  `candidates/2` also gives the doubtful ones, which the local model
  answers yes or no on (`Joseph.Dictation.Checker`): a looser match
  (Metaphone with Jaro–Winkler from 0.7, or 0.85 with an edit distance of
  at most two), where common words and capitals alone are allowed.

  This is the matcher of the benchmark of 10 December 2026, where it fixed
  19 of 35 misheard terms alone and 26 to 28 with the model, with no wrong
  change. Its limits are the ambiguous cases: it cannot tell "the fable
  model" from "the fable of the fox". That is the model's part.
  """

  alias Joseph.Dictation.Phonetic

  @stop ~w(a an the my to of and in on at for i it is with from by or so as be we you me our your this that)

  @doc "Changes it is sure of, as `%{from: span, to: term}`, in the order found."
  def correct(raw, terms) do
    words = words(raw)
    terms = prepare(terms)

    {changes, _used} =
      for n <- [3, 2, 1], i <- 0..(length(words) - n)//1, reduce: {[], MapSet.new()} do
        {changes, used} ->
          range = i..(i + n - 1)

          if Enum.any?(range, &MapSet.member?(used, &1)) do
            {changes, used}
          else
            case sure(raw, words, i, n, terms) do
              nil ->
                {changes, used}

              term ->
                {[%{from: span(raw, words, i, n), to: term} | changes],
                 MapSet.union(used, MapSet.new(range))}
            end
          end
      end

    Enum.reverse(changes)
  end

  @doc """
  `{sure, doubtful}`: what `correct/2` gives, and the looser matches it
  does not cover, for the model to judge. A match with one of the `unsure`
  terms is only ever doubtful, however close it is: they are terms nobody
  chose, such as the names of open tasks, and ordinary speech sounds like
  them too often.
  """
  def candidates(raw, terms, unsure \\ []) do
    # A word that is an unsure term as it stands is right already, so it is
    # not changed into another word like it. A change that keeps its letters
    # and only joins the words, or puts an accent or a capital back, is
    # still made.
    sure =
      raw
      |> correct(terms -- unsure)
      |> Enum.reject(&(&1.from in unsure and Phonetic.squash(&1.from) != Phonetic.squash(&1.to)))

    words = words(raw)
    prepared = prepare(terms)

    doubtful =
      for n <- [3, 2, 1], i <- 0..(length(words) - n)//1, reduce: [] do
        found ->
          span = span(raw, words, i, n)
          taken = Enum.map(sure, & &1.from) ++ Enum.map(found, & &1.from)

          cond do
            Enum.any?(taken, &(String.contains?(&1, span) or String.contains?(span, &1))) -> found
            stop_edge?(words, i, n) -> found
            String.length(Phonetic.squash(span)) < 3 -> found
            true -> maybe(found, span, doubtful(span, prepared))
          end
      end

    {sure, Enum.reverse(doubtful)}
  end

  defp maybe(found, _span, nil), do: found
  defp maybe(found, span, term), do: [%{from: span, to: term} | found]

  # Each term with its squashed form and its sound, worked out once.
  defp prepare(terms) do
    for term <- terms, term != "" do
      squashed = Phonetic.squash(term)
      %{term: term, squashed: squashed, sound: Phonetic.metaphone(squashed)}
    end
  end

  defp sure(raw, words, i, n, terms) do
    span = span(raw, words, i, n)
    squashed = Phonetic.squash(span)

    cond do
      String.length(squashed) < 4 -> nil
      n > 1 and stop_edge?(words, i, n) -> nil
      true -> best_sure(span, squashed, n, terms)
    end
  end

  defp best_sure(span, squashed, n, terms) do
    sound = Phonetic.metaphone(squashed)
    lower = String.downcase(span)

    Enum.reduce_while(terms, nil, fn t, best ->
      cond do
        span == t.term ->
          {:halt, nil}

        squashed == t.squashed and n == 1 and lower == String.downcase(t.term) ->
          {:cont, best}

        squashed == t.squashed ->
          {:halt, {t.term, :exact}}

        n == 1 and common?(lower) and
            Phonetic.unaccent(lower) != Phonetic.unaccent(String.downcase(t.term)) ->
          {:cont, best}

        String.length(squashed) >= 5 and String.length(t.squashed) >= 5 ->
          jw = Phonetic.jaro_winkler(squashed, t.squashed)
          distance = Phonetic.levenshtein(squashed, t.squashed)

          if jw >= 0.9 and (distance <= 2 or sound == t.sound) and
               distance <= max(1, div(String.length(t.squashed), 4)) and
               (best == nil or jw > elem(best, 1)),
             do: {:cont, {t.term, jw}},
             else: {:cont, best}

        true ->
          {:cont, best}
      end
    end)
    |> case do
      nil -> nil
      {term, _} -> term
    end
  end

  defp doubtful(span, terms) do
    squashed = Phonetic.squash(span)
    sound = Phonetic.metaphone(squashed)

    Enum.reduce_while(terms, nil, fn t, best ->
      cond do
        span == t.term ->
          {:halt, nil}

        abs(String.length(squashed) - String.length(t.squashed)) > 4 ->
          {:cont, best}

        true ->
          jw = Phonetic.jaro_winkler(squashed, t.squashed)
          distance = Phonetic.levenshtein(squashed, t.squashed)

          close =
            squashed == t.squashed or (sound == t.sound and jw >= 0.7) or
              (jw >= 0.85 and distance <= 2)

          if close and (best == nil or jw > elem(best, 1)),
            do: {:cont, {t.term, jw}},
            else: {:cont, best}
      end
    end)
    |> case do
      nil -> nil
      {term, _} -> term
    end
  end

  # The words of the transcript, as {start, length, text}, in bytes.
  defp words(raw) do
    ~r/[\w'’.-]+/u
    |> Regex.scan(raw, return: :index)
    |> Enum.map(fn [{start, length}] -> {start, length, binary_part(raw, start, length)} end)
  end

  # The words i to i + n - 1 with what lies between them, without a full
  # stop at the end.
  defp span(raw, words, i, n) do
    {start, _, _} = Enum.at(words, i)
    {last, length, _} = Enum.at(words, i + n - 1)
    raw |> binary_part(start, last + length - start) |> String.trim_trailing(".")
  end

  defp stop_edge?(words, i, n) do
    {_, _, first} = Enum.at(words, i)
    {_, _, last} = Enum.at(words, i + n - 1)
    String.downcase(first) in @stop or String.downcase(String.trim_trailing(last, ".")) in @stop
  end

  @doc "Whether `word`, in lower case, is a common English word."
  def common?(word) do
    words =
      case :persistent_term.get({__MODULE__, :common}, nil) do
        nil ->
          set =
            :joseph
            |> Application.app_dir("priv/dictation/common_words.txt")
            |> File.read!()
            |> String.split("\n", trim: true)
            |> MapSet.new()

          :persistent_term.put({__MODULE__, :common}, set)
          set

        set ->
          set
      end

    MapSet.member?(words, word)
  end
end
