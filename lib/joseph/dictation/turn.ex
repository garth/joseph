defmodule Joseph.Dictation.Turn do
  @moduledoc """
  Whether the speaker has finished: how long a dictation that a pause
  ends (the assistant gesture's) waits in a quiet before it stops.

  A fixed wait is wrong both ways. Short, it cuts a speaker off while
  they think; long, it leaves them looking at the phone after a question
  that was plainly over. So when the page has heard a short quiet after
  speech it says so (`quiet` on `JosephWeb.DictationChannel`), and the
  last eight seconds of the audio before it go to the turn model in `joseph-voice`
  (`nix/voice/joseph_voice.py`: Pipecat's Smart Turn, which listens to
  how the words were said and needs no transcript). Its answer is the
  probability that the speaker has finished, and `verdict/2` makes one of
  three things of it:

    * `:finished`, at `:turn_finished` (0.8) or more: wait `:turn_short_ms`
      (600 ms) in all.
    * `:unfinished`, at `:turn_unfinished` (0.3) or less: wait
      `:turn_long_ms` (3 s).
    * `:unsure`, between them or with no answer: the page's own wait
      (1.5 s), as before.

  The live text has a say as well, and only one way. `veto?/1` is true
  when its last word is one nobody ends on ("and", "because", "the", "um"),
  and then the verdict is `:unfinished` whatever the model said. It can
  lengthen the wait and never shorten it: the live model drops and
  rewrites last words too often to be believed when it says a sentence
  is over.

  The settings (`config :joseph, :dictation`):

    * `:turn_url`: where `joseph-voice` listens (`JOSEPH_VOICE_URL`).
      Without it nothing here is used.
    * `:turn`: `"shadow"`, `"on"` or `"off"` (`JOSEPH_DICTATION_TURN`).
      In `"shadow"`, the default, the verdicts are worked out and logged
      and the page is told nothing, so every dictation still ends at
      the page's own wait. `"on"` acts on them.
    * `:turn_finished`, `:turn_unfinished`, `:turn_short_ms`,
      `:turn_long_ms`: as above.
    * `:turn_timeout`: how long the model is given, 400 ms. Later than
      that the verdict would come after the short wait.

  What is logged of a verdict is its numbers (`log/2`): never the audio
  and never a word of the text.
  """

  require Logger

  alias Joseph.Dictation

  @seconds 8

  # Words a sentence does not end on: conjunctions, articles and
  # possessives, and fillers. The live text ending on one means there is
  # more to come. Prepositions and "so" are left out, because questions
  # and answers do end on them ("who is it for", "I think so"), and a
  # wrong veto costs the speaker a wait of three seconds.
  @joining ~w(and but or nor because if than while whereas although unless until
              the a an my your our their
              um uh er erm ah hmm plus)

  @type verdict :: :finished | :unsure | :unfinished

  @doc "`\"shadow\"`, `\"on\"` or `\"off\"`: off without the model's address."
  def mode do
    config = Dictation.config()

    cond do
      not (is_binary(config[:turn_url]) and config[:turn_url] != "") -> "off"
      config[:turn] in ["on", "shadow"] -> config[:turn]
      true -> "off"
    end
  end

  @doc "Whether verdicts are worked out at all."
  def enabled?, do: mode() != "off"

  @doc "Whether the page is told the verdicts, to act on them."
  def acting?, do: mode() == "on"

  @doc "Bytes of the audio the model hears: the last eight seconds."
  def window_bytes, do: @seconds * Dictation.bytes_per_second()

  @doc """
  Asks the turn model about `pcm`, the end of a dictation's audio.
  Returns `{:ok, probability}` that the speaker has finished, or
  `{:error, reason}`.
  """
  def probability(pcm) when is_binary(pcm) do
    config = Dictation.config()

    options =
      [
        url: String.trim_trailing(config[:turn_url] || "", "/") <> "/turn",
        body: pcm,
        headers: [{"content-type", "application/octet-stream"}],
        receive_timeout: config[:turn_timeout],
        connect_options: [timeout: config[:turn_timeout]],
        retry: false
      ]
      |> Keyword.merge(config[:req_options])

    case Req.post(options) do
      {:ok, %Req.Response{status: 200, body: %{"probability" => p}}}
      when is_number(p) and p >= 0 and p <= 1 ->
        {:ok, p * 1.0}

      {:ok, %Req.Response{}} ->
        {:error, :engine_failed}

      {:error, _reason} ->
        {:error, :engine_down}
    end
  rescue
    _error -> {:error, :engine_down}
  end

  @doc """
  The verdict for a probability (or `nil`, when the model gave none) and
  whether the live text vetoes an end.
  """
  @spec verdict(float() | nil, boolean()) :: verdict()
  def verdict(_probability, true), do: :unfinished
  def verdict(nil, false), do: :unsure

  def verdict(probability, false) when is_number(probability) do
    config = Dictation.config()

    cond do
      probability >= config[:turn_finished] -> :finished
      probability <= config[:turn_unfinished] -> :unfinished
      true -> :unsure
    end
  end

  @doc """
  The quiet, in milliseconds, a verdict asks the page to wait before it
  ends the dictation, or `nil` for the page's own.
  """
  @spec wait_ms(verdict()) :: pos_integer() | nil
  def wait_ms(:finished), do: Dictation.config()[:turn_short_ms]
  def wait_ms(:unfinished), do: Dictation.config()[:turn_long_ms]
  def wait_ms(:unsure), do: nil

  @doc """
  Whether the live text ends as nobody ends a sentence: on a joining
  word or a filler, a comma, a dash or an ellipsis. Text that says
  nothing either way, the empty text included, is no veto.
  """
  def veto?(text) when is_binary(text) do
    trimmed = String.trim(text)

    cond do
      trimmed == "" -> false
      String.match?(trimmed, ~r/(,|;|:|-|–|—|…|\.\.\.)\z/u) -> true
      true -> last_word(trimmed) in @joining
    end
  end

  def veto?(_text), do: false

  defp last_word(text) do
    text
    |> String.downcase()
    |> String.split(~r/\s+/u, trim: true)
    |> List.last("")
    |> String.replace(~r/[^\p{L}\p{N}']/u, "")
  end

  @doc """
  Writes one line for a quiet whose end is known: what the model said,
  what was made of it, how long the model took, and what the speaker did
  next. Numbers and fixed words only.

  `pending` is what the channel kept of the quiet: `:probability` (or
  `nil`), `:veto`, `:verdict`, `:took_ms` and `:at_ms`, the length of
  the dictation when the quiet came. `outcome` is `{:resumed, ms}` when
  speech began again that long after the verdict, or `{:ended, why}`
  when the dictation ended first.
  """
  def log(pending, outcome) do
    Logger.info(fn ->
      "dictation turn: mode=#{mode()} verdict=#{pending.verdict} " <>
        "p=#{number(pending.probability)} veto=#{pending.veto} " <>
        "model_ms=#{pending.took_ms || "-"} at_ms=#{pending.at_ms} " <> outcome(outcome)
    end)
  end

  defp outcome({:resumed, ms}) when is_integer(ms), do: "outcome=resumed after_ms=#{ms}"
  defp outcome({:ended, why}) when is_atom(why), do: "outcome=ended why=#{why}"

  defp number(nil), do: "-"
  defp number(p), do: :erlang.float_to_binary(p * 1.0, decimals: 2)
end
