defmodule Joseph.Dictation.Whisper do
  @moduledoc """
  The client of whisper.cpp's `whisper-server`, which runs on loopback as
  `joseph-whisper.service`. The audio goes as a WAV file in memory and
  is never written to disk here.
  """

  alias Joseph.Dictation

  @doc """
  Sends 16 kHz mono 16-bit PCM to `/inference` with `prompt` as Whisper's
  initial prompt. Returns `{:ok, text}`, or `{:error, :engine_down}` when
  the server cannot be reached, `{:error, :timeout}` when it takes longer
  than `timeout/1` allows and `{:error, :engine_failed}` when it answers
  with an error.
  """
  def transcribe(pcm, prompt) when is_binary(pcm) do
    config = Dictation.config()

    form =
      [
        file: {wav(pcm), filename: "dictation.wav", content_type: "audio/wav"},
        response_format: "json",
        temperature: "0",
        language: config[:language]
      ] ++ if(prompt in [nil, ""], do: [], else: [prompt: prompt])

    request =
      [
        url: String.trim_trailing(config[:whisper_url], "/") <> "/inference",
        form_multipart: form,
        retry: false,
        receive_timeout: timeout(pcm)
      ]
      |> Keyword.merge(config[:req_options])

    case Req.post(request) do
      {:ok, %Req.Response{status: 200, body: %{"text" => text}}} when is_binary(text) ->
        {:ok, clean(text)}

      {:ok, %Req.Response{}} ->
        {:error, :engine_failed}

      {:error, %Req.TransportError{reason: :timeout}} ->
        {:error, :timeout}

      {:error, _exception} ->
        {:error, :engine_down}
    end
  end

  @doc """
  How long Whisper may take over `pcm`: 30 s, and one more for each second
  of audio, which leaves room for the CPU, where a two-minute dictation
  takes most of a minute.
  """
  def timeout(pcm), do: 30_000 + div(byte_size(pcm) * 1000, Dictation.bytes_per_second())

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

  @doc "A WAV file around 16 kHz mono 16-bit little-endian PCM."
  def wav(pcm) do
    rate = Dictation.sample_rate()
    size = byte_size(pcm)

    <<"RIFF", size + 36::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
      rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data", size::little-32>> <>
      pcm
  end
end
