defmodule Joseph.Dictation.Correction do
  @moduledoc """
  The correction pass, after Whisper: puts misheard glossary terms and
  Joseph's names right, without leaving the machine.

  1. Misheard forms the glossary lists or dictation has learned ("Blue
     Queen" for Glühwein) are put right first.
  2. The glossary matcher (`Joseph.Dictation.Matcher`) applies the
     matches it is sure of.
  3. Its doubtful matches go to the local model (`Joseph.Dictation.Checker`)
     through the GPU queue, which answers yes or no on each. Only with the
     `local` backend, and only when there are any.

  Corrections the user undid before (`Joseph.Dictation.Learned`) are not
  made again. If the model cannot be asked or gives no usable answer, the
  matcher's fixes stand alone. A pass that would change more than half of
  the words is dropped and the transcript kept as it was.

  The result is the corrected text and each change with where it is in
  that text, counted in UTF-16 code units as the browser counts.
  """

  require Logger

  alias Joseph.Dictation
  alias Joseph.Dictation.{Checker, GPU, Learned, Matcher, Vocabulary}
  alias Joseph.History.Masks
  alias Joseph.Secrets
  alias Joseph.Sessions

  @doc """
  Whether a correction pass is set up: any, or with `:local`, the local
  model's.
  """
  def enabled?(:local), do: Dictation.correction() == "local"

  def enabled?, do: Dictation.correction() in ["matcher", "local"]

  @doc """
  Corrects `raw`. `context` may name the session in view (`:session_id`),
  and for tests and the benchmark (`mix dictation.bench`) may replace
  what is read from the vault and the log: `:terms`, `:aliases` (a list of
  `{heard, term}`), `:rejected` (a set of `{heard, term}`) and `:recent`
  (a list of messages). Returns `%{text: text, changes: [%{from: from, to: to,
  at: at, by: by}], checked: checked}`, where `by` is `"alias"`,
  `"matcher"` or `"model"`, and `checked` says whether the model answered.
  """
  def correct(raw, context \\ %{}) do
    case Dictation.correction() do
      backend when backend in ["matcher", "local"] -> run(raw, backend, context)
      _off -> %{text: raw, changes: [], checked: false}
    end
  end

  defp run(raw, backend, context) do
    terms = context[:terms] || Vocabulary.match_terms()
    rejected = context[:rejected] || Learned.rejected()

    keep = fn change ->
      not MapSet.member?(rejected, {String.downcase(change.from), change.to})
    end

    aliased = raw |> aliases(context[:aliases] || Vocabulary.aliases()) |> Enum.filter(keep)
    {sure, doubtful} = Matcher.candidates(raw, terms)
    free? = fn change -> not Enum.any?(aliased, &overlap?(&1.from, change.from)) end

    sure =
      sure |> Enum.filter(&(free?.(&1) and keep.(&1))) |> Enum.map(&Map.put(&1, :by, "matcher"))

    doubtful = Enum.filter(doubtful, &(free?.(&1) and keep.(&1)))

    {accepted, checked} =
      if backend == "local" and doubtful != [] and enabled?(:local),
        do: check(raw, doubtful, terms, context),
        else: {[], false}

    {text, changes} = apply_changes(raw, aliased ++ sure ++ accepted)

    if too_many?(raw, changes),
      do: %{text: raw, changes: [], checked: checked},
      else: %{text: text, changes: changes, checked: checked}
  end

  defp check(raw, doubtful, terms, context) do
    recent = recent(context)

    # The raw text is in the box already: a check that waits long in the
    # queue is not worth having.
    case GPU.run(:check, fn -> Checker.check(raw, doubtful, terms, recent) end, 15_000) do
      {:ok, answers} ->
        accepted =
          doubtful
          |> Enum.zip(answers)
          |> Enum.filter(fn {_change, yes} -> yes end)
          |> Enum.map(fn {change, _yes} -> Map.put(change, :by, "model") end)

        {accepted, true}

      {:error, reason} ->
        # The reason only: never the words.
        Logger.warning("Dictation: the local model gave no answer (#{inspect(reason)})")
        {[], false}
    end
  end

  # Whole-word occurrences of each misheard form, in any case.
  defp aliases(raw, pairs) do
    Enum.reduce(pairs, [], fn {heard, term}, found ->
      case Regex.run(~r/(?<![\w'])#{Regex.escape(heard)}(?![\w'])/iu, raw) do
        [words] ->
          if words == term or Enum.any?(found, &overlap?(&1.from, words)),
            do: found,
            else: found ++ [%{from: words, to: term, by: "alias"}]

        nil ->
          found
      end
    end)
  end

  defp overlap?(a, b), do: String.contains?(a, b) or String.contains?(b, a)

  @doc """
  Applies `changes` to `raw` one after another, each at the first place
  its words stand as whole words. A change of more than four words, or to
  more than five, is left out, and so is one whose words are not there.
  Returns the text and the changes made, each with `at`, its place in the
  text in UTF-16 code units.
  """
  def apply_changes(raw, changes) do
    {text, applied} =
      Enum.reduce(changes, {raw, []}, fn change, {text, applied} ->
        from = String.trim(change.from)
        to = String.trim(change.to)

        with true <- from != "" and from != to,
             true <- length(String.split(from)) <= 4 and length(String.split(to)) <= 5,
             [{start, length}] <-
               Regex.run(~r/(?<![\w'])#{Regex.escape(from)}(?![\w'])/u, text, return: :index) do
          delta = byte_size(to) - length

          applied =
            Enum.map(applied, fn {at, done} ->
              if at > start, do: {at + delta, done}, else: {at, done}
            end)

          text =
            binary_part(text, 0, start) <>
              to <> binary_part(text, start + length, byte_size(text) - start - length)

          {text, [{start, %{change | from: from, to: to}} | applied]}
        else
          _ -> {text, applied}
        end
      end)

    changes =
      applied
      |> Enum.sort_by(fn {at, _change} -> at end)
      |> Enum.map(fn {at, change} ->
        Map.put(change, :at, utf16_length(binary_part(text, 0, at)))
      end)

    {text, changes}
  end

  defp utf16_length(text),
    do: text |> :unicode.characters_to_binary(:utf8, :utf16) |> byte_size() |> div(2)

  # More than half of the words, in more than three places.
  defp too_many?(raw, changes) do
    words = raw |> String.split() |> length()
    changed = changes |> Enum.map(&length(String.split(&1.from))) |> Enum.sum()
    length(changes) > 3 and changed * 2 > words
  end

  # A few recent messages of the conversation with Joseph, which help the
  # model judge whether "the fable model" means Fable. They go to a model,
  # so each is read from its masked copy (`Joseph.History.Masks`), as
  # Joseph's own history is, and only then cut; a message with no copy of
  # the current rules yet is left out. Messages a caller gives are masked
  # here too.
  defp recent(context) do
    case context[:recent] do
      recent when is_list(recent) ->
        recent |> Enum.filter(&is_binary/1) |> Enum.map(&Secrets.masked/1) |> cut()

      _none ->
        case Sessions.coordinator() do
          nil -> []
          session -> session.id |> Sessions.recent_events(30) |> masked_messages() |> cut()
        end
    end
  end

  defp masked_messages(events) do
    events
    |> Enum.filter(&(&1.type in ["input_queued", "user_notified"]))
    |> Masks.swap()
    |> Enum.flat_map(fn
      %{type: "input_queued", sender: "user", payload: payload} -> List.wrap(payload["text"])
      %{type: "user_notified", payload: payload} -> List.wrap(payload["message"])
      _event -> []
    end)
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(&1 == Masks.pending() or Secrets.withheld?(&1)))
  end

  defp cut(messages), do: messages |> Enum.take(-3) |> Enum.map(&String.slice(&1, 0, 200))
end
