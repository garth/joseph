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
  when it stops short: on a word nobody ends on ("and", "because", "the",
  "um"), or on one that wants another after it where it stands ("remind me
  to buy", "can you add", "how far is it from"). Then the verdict is
  `:unfinished` whatever the model said, because the model goes by the
  sound, and "remind me to buy" sounds finished. It can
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
  # more to come. "So" is left out, because answers end on it ("I think
  # so"), and a wrong veto costs the speaker a wait of three seconds.
  # Prepositions depend on the sentence they end, and are in `wanting?/1`.
  @joining ~w(and but or nor because if than while whereas although unless until
              the a an my your our their its every
              i'm we're you're they're i've we've they've you've who's i'll we'll they'll
              um uh er erm ah hmm plus)

  # The lists of `wanting?/1`. They are of the commonest words, and a
  # sentence that ends on none of them is left to the turn model.
  @prepositions ~w(to for with from of about at between into in on by per via onto towards
                   under over during without)

  @wants_object ~w(add ask bring book buy call cancel change check clean close collect compare create
                   delete email fetch find fix get give invite know make merge message move need open
                   order pay post print put remove renew replace return review schedule send set show
                   take tell text translate update want water write)

  # A subject here has its verb still to come: "tell Anna that they".
  @subjects ~w(i we he she they)
  @before_subject ~w(that if when whether because before after until while says)
  # "Nothing else to add".
  @anything ~w(nothing anything something else)

  @particles ~w(up off on out in)
  @phrasal_verbs ["pick up", "look up", "set up", "tidy up", "drop off", "turn off", "turn on"] ++
                   ["switch off", "switch on", "find out", "take out", "put out", "fill in"]

  @addressing ~w(remind tell ask)
  @pronouns ~w(it he she they that this there i you we)
  @relative ~w(what who which where how why whose)
  @asking ~w(what who whom whose which where when why how is are was were do does did can could will
             would should has have)

  @that_follows ~r/\A(?:tell|remind) \S+(?: on \S+| tomorrow)? that\z|\b(?:saying|note) that\z/

  @open_questions [
    # "What's the weather in", "what's the distance between".
    ~r/\Awhat(?:'s| is| are| was) the .*\S+ (?:in|of|between|from|to|at)\z/,
    # "What's the best way to", "is it a good time to".
    ~r/\b(?:way|time|place|reason|day|person) to\z/,
    ~r/\bbetween\z/,
    # "How long does it take to", "how do I get to", "how far is it from".
    ~r/\Ahow .*\b(?:take|get) to\z/,
    ~r/\Ahow far .*\b(?:to|from)\z/,
    ~r/\Ahow (?:do|can|should) (?:i|you|we) (?:spell|make|say|get)\z/,
    ~r/\Ahow (?:much|many) \S+ (?:are|live) in\z/,
    ~r/\Ahow (?:much|many) (?!of\b)\S+ (?:is|are)\z/
  ]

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
  word or a filler, a comma, a dash or an ellipsis, or on a word that
  wants another after it (`wanting?/1`). Text that says nothing either
  way, the empty text included, is no veto.
  """
  def veto?(text) when is_binary(text) do
    trimmed = String.trim(text)
    words = last_sentence(trimmed)

    cond do
      words == [] -> false
      String.match?(trimmed, ~r/(,|;|:|-|–|—|…|\.\.\.)\z/u) -> true
      true -> List.last(words) in @joining or wanting?(words)
    end
  end

  def veto?(_text), do: false

  # Whether the sentence stops where its last word wants another. The
  # turn model hears "remind me to buy" as finished, because it is said
  # as a finished sentence is, and only the words tell them apart.
  #
  # An order and a question are read differently. "Send it to" wants a
  # name, while "who should I send it to" is a whole question, so a
  # question is held only where its own shape leaves something out.
  defp wanting?(words) do
    question? = first_word(words) in @asking and not asks_to_do?(words)

    if question?, do: question_wants?(words), else: order_wants?(words)
  end

  defp order_wants?(words) do
    [last | before] = Enum.reverse(words)
    previous = List.first(before)
    # "Remind me what I asked for" has its object already, and so has
    # "the one I was looking for".
    asked? = Enum.any?(before, &(&1 in @relative or &1 in @anything)) or relative_clause?(words)

    cond do
      # "Remind me", "tell Joseph", "ask Joseph".
      length(words) == 2 and hd(words) in @addressing ->
        true

      {previous, last} in [{"takes", "to"}, {"get", "to"}] ->
        true

      last in @prepositions ->
        not asked? and not phrasal?(words, previous, last)

      # "Remind me to buy", "can you add", "please order".
      last in @wants_object ->
        not asked? and led?(before)

      # "Remind me to pick up", "can you turn off".
      last in @particles ->
        verb_particle?(previous, last) and led?(tl(before))

      last in ~w(whether when which called named saying as) ->
        before != [] and not asked?

      last in @subjects ->
        previous in @before_subject

      # "Could you", "could you please", "we should probably".
      last in ~w(you please) ->
        asks_to_do?(words) and length(words) < 4

      last in ~w(also probably) or {previous, last} == {"half", "past"} ->
        before != []

      last == "that" ->
        String.match?(Enum.join(words, " "), @that_follows)

      # "The next thing is", and never "what the time is" or "it is".
      last in ~w(is are was were) ->
        length(words) > 2 and not asked? and previous not in @pronouns

      true ->
        false
    end
  end

  # A clause with a subject of its own after a noun: "the file I asked for",
  # "the colours we settled on".
  defp relative_clause?(words) do
    words
    |> Enum.drop(1)
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.any?(fn [before, subject] ->
      subject in @subjects and before not in @before_subject and
        before not in ~w(and but or so then where)
    end)
  end

  defp question_wants?(words) do
    text = Enum.join(words, " ")
    Enum.any?(@open_questions, &String.match?(text, &1))
  end

  # What comes before a verb that is still to be given its object.
  defp led?(["to" | _]), do: true
  defp led?(["please"]), do: true
  defp led?(["i" | _]), do: true
  defp led?(before), do: before |> Enum.reverse() |> then(&(length(&1) == 2 and asks_to_do?(&1)))

  # "Turn it on", "log me in" and "carry on" are whole.
  defp phrasal?(_words, nil, _last), do: false
  defp phrasal?([first | _], _previous, "on") when first in ~w(turn switch put leave), do: true
  defp phrasal?([first | _], _previous, "in") when first in ~w(log sign clock check), do: true

  defp phrasal?(_words, previous, last) when last in ~w(in on over),
    do:
      previous in ~w(log sign come go carry move hold keep turn switch start it that this them me us way later)

  defp phrasal?(_words, _previous, _last), do: false

  defp verb_particle?(verb, particle), do: ((verb || "") <> " " <> particle) in @phrasal_verbs

  # "Can you add" is an order, though it is put as a question.
  defp asks_to_do?([aux, "you" | _]), do: aux in ~w(can could would will)
  defp asks_to_do?(_words), do: false

  # "What's" and "who's" ask as "what" and "who" do.
  defp first_word([first | _]), do: first |> String.split("'") |> hd()

  # The words of the last sentence, in lower case and without marks.
  defp last_sentence(text) do
    text
    |> String.downcase()
    |> String.replace("’", "'")
    |> String.split(~r/[.?!]\s+/u, trim: true)
    |> List.last("")
    |> String.split(~r/\s+/u, trim: true)
    |> Enum.map(&String.replace(&1, ~r/[^\p{L}\p{N}']/u, ""))
    |> Enum.reject(&(&1 == ""))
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
