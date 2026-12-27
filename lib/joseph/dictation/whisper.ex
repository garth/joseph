defmodule Joseph.Dictation.Whisper do
  @moduledoc """
  The client of whisper.cpp's `whisper-server`, which runs on loopback as
  `joseph-whisper.service`. The audio goes as a WAV file in memory and
  is never written to disk here.

  What comes back is checked before it reaches the message box
  (`garbled/2`). Text that looks like a broken GPU's output, such as
  "GGGGGGGG" or a line of "!", is not used: the same audio goes to Whisper
  once more, since the fault comes and goes, and if that is no better the
  text is refused and `joseph-whisper` is asked to restart. Text that
  loops, or has more words than the audio could hold, is refused at once
  and without a restart, because Whisper does that by itself on noise.
  """

  require Logger

  alias Joseph.Dictation

  @doc """
  Sends 16 kHz mono 16-bit PCM to `/inference` with `prompt` as Whisper's
  initial prompt. Returns `{:ok, text}`, or `{:error, :engine_down}` when
  the server cannot be reached, `{:error, :timeout}` when it takes longer
  than `timeout/1` allows and `{:error, :engine_failed}` when it answers
  with an error, and `{:error, :garbled}` when the text is refused (see
  `garbled/2`).
  """
  def transcribe(pcm, prompt) when is_binary(pcm), do: transcribe(pcm, prompt, :first)

  defp transcribe(pcm, prompt, pass) do
    config = Dictation.config()

    case post(config[:whisper_url], pcm, prompt, [response_format: "json"], timeout(pcm)) do
      {:ok, %{"text" => text}} when is_binary(text) ->
        text = clean(text)

        case garbled(text, pcm) do
          :ok ->
            {:ok, text}

          :broken when pass == :first ->
            log_refused(:broken, text, pcm, "; trying the same audio once more")
            transcribe(pcm, prompt, :second)

          kind ->
            log_refused(kind, text, pcm, "")
            if kind == :broken, do: Dictation.request_restart(:whisper)
            {:error, :garbled}
        end

      {:ok, _body} ->
        {:error, :engine_failed}

      error ->
        error
    end
  end

  # The kind and the lengths only: never the words.
  defp log_refused(kind, text, pcm, then) do
    seconds = Float.round(byte_size(pcm) / Dictation.bytes_per_second(), 1)

    Logger.warning(
      "Dictation: Whisper's text was refused as #{kind} " <>
        "(#{String.length(text)} characters for #{seconds} s of audio)#{then}"
    )
  end

  @live_timeout 10_000

  @doc """
  A live pass: sends `pcm` to the `whisper-server` at `url`, a small
  model's, and returns `{:ok, words}`, each `%{text: text, start: s, end:
  e}` with its times in seconds from the start of `pcm`, in the order
  said. Whisper's markers for what is not speech are left out.

  It asks for no fallback to higher temperatures, which would decode the
  audio again, and gives up after ten seconds. Text that `garbled/2`
  refuses is `{:error, :garbled}`, with no restart and nothing logged: a
  live pass is only a preview, and the final pass checks its own text.
  The other errors are those of `transcribe/2`.
  """
  def words(pcm, prompt, url) when is_binary(pcm) do
    fields = [response_format: "verbose_json", temperature_inc: "0"]

    case post(url, pcm, prompt, fields, @live_timeout) do
      {:ok, %{"segments" => segments}} when is_list(segments) ->
        words = segments |> Enum.flat_map(&tokens/1) |> join_tokens()

        case garbled(Enum.map_join(words, " ", & &1.text), pcm) do
          :ok -> {:ok, words}
          _kind -> {:error, :garbled}
        end

      {:ok, _body} ->
        {:error, :engine_failed}

      error ->
        error
    end
  end

  defp post(url, pcm, prompt, fields, timeout) do
    config = Dictation.config()

    form =
      [
        file: {wav(pcm), filename: "dictation.wav", content_type: "audio/wav"},
        temperature: "0",
        language: config[:language]
      ] ++ fields ++ if(prompt in [nil, ""], do: [], else: [prompt: prompt])

    request =
      [
        url: String.trim_trailing(url, "/") <> "/inference",
        form_multipart: form,
        retry: false,
        receive_timeout: timeout
      ]
      |> Keyword.merge(config[:req_options])

    case Req.post(request) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %Req.Response{}} -> {:error, :engine_failed}
      {:error, %Req.TransportError{reason: :timeout}} -> {:error, :timeout}
      {:error, _exception} -> {:error, :engine_down}
    end
  end

  # whisper-server's `words` are its tokens: " Ask", " NY", "X", "OS", ",".
  defp tokens(%{"words" => words}) when is_list(words) do
    for %{"word" => text, "start" => start, "end" => stop} <- words,
        is_binary(text) and is_number(start) and is_number(stop),
        do: %{text: text, start: start / 1, end: stop / 1}
  end

  defp tokens(_segment), do: []

  @doc false
  # Tokens into words: a token that begins with a space begins a word, and
  # any other is part of the word before it. Markers such as
  # `[BLANK_AUDIO]` go.
  def join_tokens(tokens) do
    tokens
    |> Enum.reduce([], fn token, words ->
      case {words, token.text} do
        {[word | rest], <<c, _::binary>> = text} when c not in [?\s, ?\n] ->
          [%{word | text: word.text <> text, end: token.end} | rest]

        _ ->
          [%{token | text: String.trim(token.text)} | words]
      end
    end)
    |> Enum.reverse()
    |> Enum.map(&%{&1 | text: clean(&1.text)})
    |> Enum.reject(&(&1.text == ""))
  end

  @doc """
  How long Whisper may take over `pcm`: 30 s, and one more for each second
  of audio, which leaves room for the CPU, where a two-minute dictation
  takes most of a minute.
  """
  def timeout(pcm), do: 30_000 + div(byte_size(pcm) * 1000, Dictation.bytes_per_second())

  @doc """
  The longest `transcribe/2` can take over `pcm`: the time of two passes,
  since text that looks broken has the same audio sent once more.
  """
  def longest(pcm), do: 2 * timeout(pcm)

  @doc """
  Whisper's text as one line: its line breaks and leading spaces go, and
  so do the markers it writes for what is not speech, such as
  `[BLANK_AUDIO]` and `(music)`.
  """
  def clean(text) do
    text
    |> String.replace(~r/\[[A-Z_ ]+\]|\((?:music|silence|applause|laughter|inaudible)\)/i, " ")
    |> String.split()
    |> Enum.join(" ")
  end

  @doc """
  Whether `text`, Whisper's cleaned text for `pcm`, is fit for the box:

    * `:broken`: what a GPU gives when its numbers have gone wrong (NaN),
      which no speech makes: one character other than a digit ten times or
      more in a row, or at least eight characters of which under a quarter
      are letters or digits;
    * `:looping`: one to four words said six times or more in a row, or
      more than seven words a second over at least fifteen words;
    * `:ok` otherwise.
  """
  def garbled(text, pcm) do
    cond do
      broken?(text) -> :broken
      looping?(text, pcm) -> :looping
      true -> :ok
    end
  end

  defp broken?(text) do
    chars = text |> String.replace(~r/\s/u, "") |> String.graphemes()
    sensible = Enum.count(chars, &String.match?(&1, ~r/^[\p{L}\p{N}]/u))

    String.match?(text, ~r/([^\s\p{N}])\1{9,}/u) or
      (length(chars) >= 8 and sensible * 4 < length(chars))
  end

  defp looping?(text, pcm) do
    words = text |> String.downcase() |> String.split()
    seconds = byte_size(pcm) / Dictation.bytes_per_second()

    (length(words) >= 15 and length(words) > 7 * seconds) or
      Enum.any?(1..4, &repeats?(words, &1))
  end

  # Whether some run of `n` words comes six times or more in a row.
  defp repeats?(words, n) when length(words) < n * 6, do: false

  defp repeats?([_ | rest] = words, n) do
    gram = Enum.take(words, n)

    words |> Enum.chunk_every(n) |> Enum.take(6) |> Enum.all?(&(&1 == gram)) or
      repeats?(rest, n)
  end

  @doc "A WAV file around 16 kHz mono 16-bit little-endian PCM."
  def wav(pcm) do
    rate = Dictation.sample_rate()
    size = byte_size(pcm)

    <<"RIFF", size + 36::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
      rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data", size::little-32>> <>
      pcm
  end
end
