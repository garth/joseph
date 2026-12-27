defmodule Joseph.QuickAnswers do
  @moduledoc """
  The quick lane: a short answer to a request spoken at a locked phone,
  given without an unlock and without Joseph.

  `answer/2` takes the words of one dictation and returns
  `{:quick, kind, answer}` or `{:unlock, reason}`. An unlock is the
  outcome of everything that is not plainly quick, of every doubt and of
  every failure, and the request then goes the way it always has: the
  phone is unlocked and the words are sent to Joseph.

  A request goes through these in order, and the first to answer ends it:

    1. `Joseph.QuickAnswers.Compute`: a sum, a conversion, the time or the
       date, worked out in code (`:sum`, `:conversion`, `:time`, `:date`).
    2. `Joseph.QuickAnswers.Limiter`: no more than ten of what follows in
       ten minutes.
    3. `Joseph.QuickAnswers.Weather`: the weather where the phone is, or in
       a town the request names, which is found in a list on the server
       (`Joseph.QuickAnswers.Places`, `:weather`).
    4. `Joseph.QuickAnswers.Words`: the word list, in code, which refuses
       anything about a person, the user's things, something to be done,
       something said earlier, something that changes from day to day, or
       a name the server knows (`Joseph.QuickAnswers.Names`).
    5. `Joseph.QuickAnswers.Classifier`: the local model, which has to be
       sure the request is general knowledge.
    6. `Joseph.QuickAnswers.Model`: the answer (`:answer`).

  A question's first word is the one most often misheard or lost, because
  the user starts to speak as the microphone opens: "What's the capital of
  France?" comes as "Was the capital of France?" or "The capital of
  France?". So a request that begins "was the", "that's the" or "the", and
  that the word list takes for no question or the local model is not sure
  of, is read once more as "What's the ...?". The second reading goes
  through every step but the limiter, and the answer is to it. A request
  refused for any other reason, such as a person or a name in it, gets no
  second reading.

  The "What's" before a sum is misheard too: "What's 15% of 240?" comes as
  "That's 15% of 240." So a request that begins "that's" or "was" and then
  a number, and that the calculator has no answer to as it was heard, is
  offered to the calculator once more as "What is ...?". Only a sum or a
  conversion is taken from it. No model is given that reading, and with no
  answer the request goes on as it was heard. Two numbers joined by a
  stroke, a dash or an "x" ("24/7", "50-50", "4x4") are left alone, because
  they are as often a phrase as a sum.

  ## What the lane cannot reach

  This is the security boundary, and it is kept by what the code calls,
  whatever a request says. The lane has no tools. It reads no session, no
  event, no input, no file and nothing in the vault, and it writes
  nothing: no event, no input, no draft. A model here is sent a fixed
  instruction and the request's words, so there is nothing private in
  front of it to give away, and its answer can do nothing but be shown
  and read out. What the lane does read of the server is the list of
  names, used only to refuse, and the time zone a browser last reported,
  for the clock.

  For a question about the weather that names no place, it also asks the
  app of the phone that was spoken to where it is, to about a kilometre
  (`Joseph.Phone.Location.nearby/2`). That goes to the weather service and
  to nothing else: no model is given it, the answer does not say it, and
  it is neither kept nor logged.

  Nothing of a request or an answer is logged: the log line has the lane,
  the kind or reason and the time taken.

  ## Settings

  `config :joseph, :quick_answers`, from the `JOSEPH_QUICK_*` variables
  that `services.joseph.dictation.quick` sets:

    * `:enabled` (false): whether the lane is offered at all;
    * `:answers`: `"local"` (the local model) or `"anthropic"`;
    * `:model` and `:key_file`: Anthropic's model and the file with the
      API key;
    * `:place`, `:latitude`, `:longitude`: the place whose weather is
      given when the phone does not say where it is. They may be left out;
    * `:threshold` (0.975), `:classifier_timeout`, `:answer_timeout`,
      `:location_timeout`, `:weather_timeout`, `:limit` and `:window_ms`;
    * `:wait` (9000): the milliseconds the dictation channel gives the
      whole of an answer before it tells the page to ask for the unlock;
    * `:req_options`: merged into the requests to the outside services,
      for tests.
  """

  require Logger

  alias Joseph.Dictation.Correction
  alias Joseph.Dictation.Matcher
  alias Joseph.Dictation.Vocabulary
  alias Joseph.QuickAnswers.Classifier
  alias Joseph.QuickAnswers.Compute
  alias Joseph.QuickAnswers.Limiter
  alias Joseph.QuickAnswers.Model
  alias Joseph.QuickAnswers.Names
  alias Joseph.QuickAnswers.Phrase
  alias Joseph.QuickAnswers.Weather
  alias Joseph.QuickAnswers.Words
  alias Joseph.Schedules.Zone

  # What Whisper writes for a "What's the" it half heard, and the refusals
  # that such a mishearing explains.
  @half_heard ~r/\A\s*(?:was the|that['’]s the|the)\s+(.*?)[\s.?!]*\z/isu
  @explained [:not_a_question, :unsure]

  # What Whisper writes for the "What's" before a sum, and the ways two
  # numbers are joined in what is more often a phrase ("24/7", "4x4").
  @half_heard_sum ~r/\A\s*(?:that['’]s|was)\s+(.*)\z/isu
  @joined_numbers ~r/\d[-−–\/x×]\d/iu

  # Longest request a model is shown, in characters.
  @longest 400

  @doc "The settings, with their defaults filled in."
  def config do
    defaults = [
      enabled: false,
      answers: "local",
      model: "claude-haiku-5-5",
      key_file: nil,
      place: nil,
      latitude: nil,
      longitude: nil,
      threshold: 0.975,
      classifier_timeout: 2500,
      answer_timeout: 8000,
      location_timeout: 3000,
      weather_timeout: 4000,
      limit: 10,
      window_ms: 600_000,
      wait: 9000,
      req_options: []
    ]

    Keyword.merge(defaults, Application.get_env(:joseph, :quick_answers, []))
  end

  @doc "Whether the lane is switched on."
  def enabled?, do: config()[:enabled] == true

  @doc """
  The quick answer to `text`, one dictation's words, or the reason it
  waits for an unlock. `opts[:device]` is the id of the device that was
  spoken to, whose app is asked where it is when the weather is wanted.
  `opts[:context]` is the dictation's, as `Joseph.Dictation.Correction`
  takes it. `opts[:now]` is the instant it was asked, for tests.
  """
  def answer(text, opts \\ []) when is_binary(text) do
    started = System.monotonic_time(:millisecond)

    result =
      try do
        decide(text, Keyword.put_new_lazy(opts, :now, &DateTime.utc_now/0))
      rescue
        _ -> {:unlock, :error}
      catch
        _, _ -> {:unlock, :error}
      end

    ms = System.monotonic_time(:millisecond) - started

    case result do
      {:quick, kind, _answer} -> Logger.info("Quick answer: lane=quick kind=#{kind} ms=#{ms}")
      {:unlock, reason} -> Logger.info("Quick answer: lane=unlock reason=#{reason} ms=#{ms}")
    end

    result
  end

  defp decide(text, opts) do
    plain = Phrase.plain(text)

    cond do
      not enabled?() -> {:unlock, :off}
      plain == "" -> {:unlock, :empty}
      length(Phrase.words(plain)) > Words.max_words() -> {:unlock, :long}
      true -> computed(text, plain, opts)
    end
  end

  defp computed(text, plain, opts) do
    {zone, _source} = Zone.of_user()

    case Compute.answer(plain, opts[:now], zone) do
      {:ok, kind, sentence} ->
        {:quick, kind, sentence}

      :none ->
        case misheard_sum(text, opts[:now], zone) do
          {:ok, kind, sentence} -> {:quick, kind, sentence}
          :none -> if Limiter.allow?(), do: read(text, plain, opts), else: {:unlock, :rate}
        end
    end
  end

  # "That's 15% of 240" as "What is 15% of 240", for the calculator alone.
  defp misheard_sum(text, now, zone) do
    with [_text, rest] <- Regex.run(@half_heard_sum, text),
         false <- Regex.match?(@joined_numbers, rest),
         plain = Phrase.plain("What is " <> rest),
         true <- Regex.match?(~r/\Awhat is (?:minus |-)?\d/, Compute.numbers(plain)),
         {:ok, kind, sentence} when kind in [:sum, :conversion] <-
           Compute.answer(plain, now, zone) do
      {:ok, kind, sentence}
    else
      _ -> :none
    end
  end

  # The words as they were heard, and then as they may have been said.
  defp read(text, plain, opts) do
    heard = asked(text, plain, opts)
    second = second_reading(text)

    if second && match?({:unlock, reason} when reason in @explained, heard) do
      plain = Phrase.plain(second)
      {zone, _source} = Zone.of_user()

      case Compute.answer(plain, opts[:now], zone) do
        {:ok, kind, sentence} -> {:quick, kind, sentence}
        :none -> asked(second, plain, opts)
      end
    else
      heard
    end
  end

  @doc """
  `text` with a misheard or lost "What's the" put back at its start, or
  `nil` when it does not begin as one of those does.

      iex> Joseph.QuickAnswers.second_reading("Was the capital of France?")
      "What's the capital of France?"
      iex> Joseph.QuickAnswers.second_reading("Was Napoleon short?")
      nil
  """
  def second_reading(text) when is_binary(text) do
    case Regex.run(@half_heard, text) do
      [_text, rest] when rest != "" -> "What's the " <> rest <> "?"
      _other -> nil
    end
  end

  defp asked(text, plain, opts) do
    names = Names.list()

    case Weather.asks(plain, names) do
      :none ->
        if misheard?(text, names, opts),
          do: {:unlock, :name},
          else: general(text, plain, names)

      :private ->
        {:unlock, :private_place}

      # Not a town, so it may be somebody's name, and it goes no further.
      :unlisted ->
        {:unlock, :no_such_place}

      {day, place} ->
        if match?({:town, _town}, place) and misheard?(text, names, opts),
          do: {:unlock, :name},
          else: weather(day, place, [wind: Weather.windy?(plain)] ++ opts)
    end
  end

  # The words are Whisper's own, from before the correction pass, so a
  # private name it misheard is looked for too, in the reading that has
  # every likely name put in. This comes before any of the words go to a
  # model or to another service.
  defp misheard?(text, names, opts) do
    context = opts[:context] || %{}

    # A name that is one common word ("weather" for a topic) would be heard
    # in too many harmless questions, so it counts only when it is said.
    sought = Enum.reject(names, &Matcher.common?/1)

    context =
      Map.put_new_lazy(context, :terms, fn -> Vocabulary.match_terms(context) ++ sought end)

    likely = text |> Correction.likely(context) |> Phrase.plain()
    likely != Phrase.plain(text) and Words.names?(likely, names)
  end

  defp weather(day, place, opts) do
    case Weather.answer(day, place, opts) do
      {:ok, sentence} -> {:quick, :weather, sentence}
      {:error, reason} -> {:unlock, reason}
    end
  end

  defp general(text, plain, names) do
    shown = shown(text)

    with nil <- Words.refusal(plain, names),
         :quick <- Classifier.classify(shown),
         {:ok, answer} <- Model.answer(shown) do
      {:quick, :answer, answer}
    else
      {:unlock, reason} -> {:unlock, reason}
      {:error, reason} -> {:unlock, reason}
      reason when is_atom(reason) -> {:unlock, reason}
    end
  end

  # The request as a model is shown it: one line, no control characters,
  # and no longer than a spoken question is.
  defp shown(text) do
    text
    |> String.replace(~r/[\p{Cc}\p{Cf}\p{Co}\p{Cs}\s]+/u, " ")
    |> String.trim()
    |> String.slice(0, @longest)
  end
end
