defmodule Joseph.Dictation.Interim do
  @moduledoc """
  Live text while the user speaks, from the live passes over the audio
  (`Joseph.Dictation.interim/2`). It is only a preview: the final pass
  transcribes the whole dictation again with the large model, and its
  text replaces this.

  Each pass transcribes the window of audio from `offset/1` to the end,
  so a pass costs about the same however long the dictation has run.
  Words are settled by local agreement (LocalAgreement-2, as in
  whisper_streaming by Macháček, Dabre and Bojar, 2023): a word is
  settled once two passes in a row agree on it and on every word before
  it. Settled words never change, so they do not flicker; the rest of the
  last pass is shown as tentative.

  Each pass hears the window's settled words again before the new ones.
  They are found by the words themselves, aligned with the settled words
  as a diff would, not by Whisper's times, which are too rough for it: a
  word's time can move by half a second from one pass to the next.

  Times are used only to move the window on. Once it is longer than 12
  seconds it is cut at the end of the last settled word, when that word
  ends a sentence or a pause follows it, and the settled text's last words
  become part of the next pass's prompt. At 20 seconds it is cut at the
  last settled word whatever follows, and if nothing has settled, what
  the last pass heard up to six seconds from the end is settled as it
  stands.
  """

  defstruct committed: [], window: [], hypothesis: [], offset: 0.0

  @type word :: %{text: String.t(), start: float(), end: float()}
  @type t :: %__MODULE__{
          committed: [word()],
          window: [word()],
          hypothesis: [word()],
          offset: float()
        }

  @trim_after 12.0
  @max_window 20.0
  @keep_after_force 6.0
  # A pause after a word long enough to cut the audio there.
  @pause 0.15
  @prompt_words 20

  @doc "Nothing heard yet."
  def new, do: %__MODULE__{}

  @doc "Where the next pass's audio starts, in seconds from the start of the dictation."
  def offset(%__MODULE__{offset: offset}), do: offset

  @doc """
  The last words settled before the window, for the next pass's prompt.
  Words the window's audio holds stay out of it: Whisper takes its prompt
  as what came before the audio, and leaves out of its text words it has
  just been given.
  """
  def context(%__MODULE__{committed: committed, window: window}) do
    committed
    |> Enum.drop(-length(window))
    |> Enum.take(-@prompt_words)
    |> Enum.map_join(" ", & &1.text)
  end

  @doc "What to show: `%{stable: text, tentative: text}`."
  def text(%__MODULE__{committed: committed, hypothesis: hypothesis}) do
    %{stable: join(committed), tentative: join(hypothesis)}
  end

  @doc """
  Takes the words of a pass over the window from `offset/1`, with times
  in seconds from the window's start, when `seconds` of audio had come.
  Settles what it agrees on with the pass before and moves the window on
  if it has grown too long.
  """
  def update(%__MODULE__{} = state, words, seconds) do
    words = Enum.map(words, &%{&1 | start: &1.start + state.offset, end: &1.end + state.offset})
    {heard, fresh} = after_settled(state, words)
    {agreed, rest} = agree(state.hypothesis, fresh)

    state = %{
      state
      | committed: state.committed ++ agreed,
        window: state.window ++ agreed,
        hypothesis: rest
    }

    # This pass's own words up to the last settled one, for their times.
    trim(state, Enum.take(words, heard + length(agreed)), seconds)
  end

  # How many words at the start of the pass are the window's settled words
  # heard again, and the words after them.
  defp after_settled(%{window: []} = state, words) do
    fresh = drop_overlap(words, state.committed)
    {length(words) - length(fresh), fresh}
  end

  defp after_settled(%{window: window}, words) do
    at = aligned_end(Enum.map(window, &norm(&1.text)), Enum.map(words, &norm(&1.text)))
    {at, Enum.drop(words, at)}
  end

  # Where `heard` goes on past `settled`: just after the last settled word
  # it shares with it (as a diff aligns them), and past as many more as
  # the settled words that follow that one but were heard otherwise.
  defp aligned_end(settled, heard) do
    case last_match(settled, heard) do
      nil -> min(length(settled), length(heard))
      {i, j} -> min(j + 1 + (length(settled) - 1 - i), length(heard))
    end
  end

  # The last pair (index in `a`, index in `b`) of a longest common
  # subsequence of `a` and `b`.
  defp last_match(a, b) do
    a = List.to_tuple(a)
    b = List.to_tuple(b)
    m = tuple_size(a)
    n = tuple_size(b)

    # lengths[{i, j}]: the longest common subsequence of a[i..] and b[j..].
    lengths =
      if m == 0 or n == 0 do
        %{}
      else
        for i <- (m - 1)..0//-1, j <- (n - 1)..0//-1, reduce: %{} do
          acc ->
            value =
              if elem(a, i) == elem(b, j),
                do: 1 + Map.get(acc, {i + 1, j + 1}, 0),
                else: max(Map.get(acc, {i + 1, j}, 0), Map.get(acc, {i, j + 1}, 0))

            Map.put(acc, {i, j}, value)
        end
      end

    walk(a, b, lengths, 0, 0, nil)
  end

  defp walk(a, b, _lengths, i, j, last) when i >= tuple_size(a) or j >= tuple_size(b), do: last

  defp walk(a, b, lengths, i, j, last) do
    cond do
      elem(a, i) == elem(b, j) ->
        walk(a, b, lengths, i + 1, j + 1, {i, j})

      Map.get(lengths, {i + 1, j}, 0) >= Map.get(lengths, {i, j + 1}, 0) ->
        walk(a, b, lengths, i + 1, j, last)

      true ->
        walk(a, b, lengths, i, j + 1, last)
    end
  end

  # A word or few at the start of a new window that repeat the end of the
  # settled text, when the cut fell inside a word or Whisper heard the
  # last one again.
  defp drop_overlap([], _committed), do: []
  defp drop_overlap(words, []), do: words

  defp drop_overlap(words, committed) do
    tail = Enum.map(committed, &norm(&1.text))

    case Enum.find(min(5, length(words))..1//-1, fn n ->
           Enum.take(tail, -n) == Enum.map(Enum.take(words, n), &norm(&1.text))
         end) do
      nil -> words
      n -> Enum.drop(words, n)
    end
  end

  # The longest run at the start on which both passes agree, in the new
  # pass's spelling.
  defp agree(before, now), do: agree(before, now, [])

  defp agree([b | before], [n | now], agreed) do
    if norm(b.text) == norm(n.text),
      do: agree(before, now, [n | agreed]),
      else: {Enum.reverse(agreed), [n | now]}
  end

  defp agree(_before, now, agreed), do: {Enum.reverse(agreed), now}

  # `heard` is this pass's words up to the last settled one.
  defp trim(%{offset: offset} = state, _heard, seconds) when seconds - offset <= @trim_after,
    do: state

  defp trim(state, heard, seconds) do
    last = List.last(heard)
    settled? = state.window != [] and last != nil and last.end > state.offset

    cond do
      seconds - state.offset > @max_window ->
        force(if(settled?, do: %{state | window: [], offset: last.end}, else: state), seconds)

      settled? and boundary?(last, state.hypothesis) ->
        %{state | window: [], offset: last.end}

      true ->
        state
    end
  end

  # The window is still too long after the last settled word: what the
  # last pass heard up to a few seconds from the end is settled as it is.
  defp force(%{offset: offset} = state, seconds) when seconds - offset <= @trim_after, do: state

  defp force(state, seconds) do
    cut = seconds - @keep_after_force
    {settle, keep} = Enum.split_with(state.hypothesis, &(&1.end <= cut))

    %{
      state
      | committed: state.committed ++ settle,
        window: [],
        hypothesis: keep,
        offset: if(settle == [], do: cut, else: List.last(settle).end)
    }
  end

  # Whether the audio may be cut after `word`: it ends a sentence, or a
  # pause follows it.
  defp boundary?(word, next) do
    String.match?(word.text, ~r/[.?!]$/) or
      case next do
        [following | _] -> following.start - word.end >= @pause
        [] -> true
      end
  end

  defp join(words), do: Enum.map_join(words, " ", & &1.text)

  # Words agree whatever their case and punctuation.
  defp norm(text), do: text |> String.downcase() |> String.replace(~r/[^\p{L}\p{N}']+/u, "")
end
