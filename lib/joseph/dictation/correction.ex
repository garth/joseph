defmodule Joseph.Dictation.Correction do
  @moduledoc """
  The correction pass, after Whisper: puts misheard glossary terms and
  Joseph's names right, without leaving the machine.

  1. Misheard forms the glossary lists or dictation has learned ("Blue
     Queen" for Glühwein) are put right first.
  2. The glossary matcher (`Joseph.Dictation.Matcher`) applies the
     matches it is sure of. A match with a term nobody chose, the name of
     an open task or a word harvested from the workspace's files
     (`Joseph.Dictation.Vocabulary.unsure_terms/1`), is never sure.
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
      _off -> %{text: raw, changes: [], checked: false, fallback: nil}
    end
  end

  @doc """
  `raw` with every term it may have meant put in, the doubtful ones too,
  and whichever backend is set. Nothing is asked of a model and nothing is
  logged. The quick lane looks for private names in it
  (`Joseph.QuickAnswers`), and it is shown to nobody.
  """
  def likely(raw, context \\ %{}) do
    %{aliased: aliased, sure: sure, doubtful: doubtful} = matches(raw, context)
    {text, _changes} = apply_changes(raw, aliased ++ sure ++ doubtful)
    text
  end

  # What the glossary and the matcher find, in three lists: misheard
  # forms, matches it is sure of and doubtful ones.
  defp matches(raw, context) do
    terms = context[:terms] || Vocabulary.match_terms(context)
    rejected = context[:rejected] || Learned.rejected()

    keep = fn change ->
      not MapSet.member?(rejected, {String.downcase(change.from), change.to})
    end

    aliased =
      raw |> aliases(context[:aliases] || Vocabulary.aliases(context)) |> Enum.filter(keep)

    # Given terms are all the caller's own choice.
    unsure = if context[:terms], do: [], else: Vocabulary.unsure_terms(context)
    {sure, doubtful} = Matcher.candidates(raw, terms, unsure)
    free? = fn change -> not Enum.any?(aliased, &overlap?(&1.from, change.from)) end

    sure =
      sure |> Enum.filter(&(free?.(&1) and keep.(&1))) |> Enum.map(&Map.put(&1, :by, "matcher"))

    doubtful = Enum.filter(doubtful, &(free?.(&1) and keep.(&1)))
    %{terms: terms, aliased: aliased, sure: sure, doubtful: doubtful}
  end

  defp run(raw, backend, context) do
    %{terms: terms, aliased: aliased, sure: sure, doubtful: doubtful} = matches(raw, context)

    {accepted, checked, fallback} =
      if backend == "local" and doubtful != [] and enabled?(:local),
        do: check(raw, doubtful, terms, context),
        else: {[], false, nil}

    {text, changes} = apply_changes(raw, aliased ++ sure ++ accepted)

    result =
      if too_many?(raw, changes),
        do: %{text: raw, changes: [], checked: checked, fallback: "dropped"},
        else: %{text: text, changes: changes, checked: checked, fallback: fallback}

    report(result, backend, %{
      aliased: length(aliased),
      sure: length(sure),
      doubtful: length(doubtful),
      accepted: length(accepted),
      changes: length(changes)
    })

    result
  end

  # Counts only, never the words: to telemetry and to the debug log.
  defp report(result, backend, counts) do
    outcome = result.fallback || if(result.checked, do: "checked", else: "matched")

    :telemetry.execute([:joseph, :dictation, :correction], counts, %{
      backend: backend,
      outcome: outcome,
      fallback: result.fallback
    })

    Logger.debug(fn ->
      "Dictation correction (#{backend}): #{outcome}, " <>
        Enum.map_join(counts, ", ", fn {key, n} -> "#{key} #{n}" end)
    end)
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

        {accepted, true, nil}

      {:error, reason} ->
        # The reason only: never the words.
        Logger.warning(
          "Dictation: the local model gave no answer (#{Joseph.Failure.name(reason)})"
        )

        {[], false, if(reason in [:timeout, :busy], do: "queue", else: "model")}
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

  # A few recent messages of the conversation the user is dictating into,
  # which help the model judge whether "the fable model" means Fable: the
  # session in `context[:session_id]`, or Joseph's own conversation when
  # there is none (or it is gone). They go to a model, so each is masked.
  # Joseph's own events are read from their masked copies
  # (`Joseph.History.Masks`) and only then cut; a message with no copy of
  # the current rules yet is left out. A task's events have no copies, so
  # its messages are masked here, as `Joseph.Secrets.masked/1` does for
  # the messages a caller gives.
  defp recent(context) do
    recent_messages(context)
  rescue
    # They are a help and no more: without them the model is still asked.
    error ->
      Logger.warning(
        "Dictation: no recent messages for the model: " <>
          Joseph.Failure.describe(:error, error, __STACKTRACE__)
      )

      []
  end

  defp recent_messages(context) do
    case context[:recent] do
      recent when is_list(recent) ->
        recent |> Enum.filter(&is_binary/1) |> Enum.map(&Secrets.masked/1) |> cut()

      _none ->
        case context[:session_id] && Sessions.get_session(context[:session_id]) do
          %{kind: "coordinator"} = session -> coordinator_messages(session)
          %{} = session -> task_messages(session)
          _none -> coordinator_messages(Sessions.coordinator())
        end
    end
  end

  defp coordinator_messages(nil), do: []

  defp coordinator_messages(session) do
    session.id
    |> Sessions.recent_events_of(["input_queued", "user_notified"], 12)
    |> masked_messages()
    |> cut()
  end

  # What the user typed to the task and what the task said about its work.
  defp task_messages(session) do
    session.id
    |> Sessions.recent_events_of(["input_queued", "progress"], 12)
    |> Enum.flat_map(fn
      %{type: "input_queued", sender: "user", payload: payload} -> List.wrap(payload["text"])
      %{type: "progress", payload: payload} -> List.wrap(payload["message"])
      _event -> []
    end)
    |> Enum.filter(&is_binary/1)
    # Masked whole and only then cut: a secret that straddles a cut is
    # not found in either half.
    |> Enum.map(&Secrets.masked/1)
    |> Enum.reject(&Secrets.withheld?/1)
    |> cut()
  end

  defp masked_messages(events) do
    events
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
