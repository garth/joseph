defmodule Joseph.Dictation do
  @moduledoc """
  Dictation in the composer: the user speaks, and the words go into the
  message box. `docs/dictation.md` has the design and the hardware it
  needs.

  The page streams 16 kHz mono 16-bit PCM over the `dictation:*` channel
  (`JosephWeb.DictationChannel`), which keeps it in memory. When the user
  stops, `transcribe/2` sends it to whisper.cpp's `whisper-server` on
  loopback (`Joseph.Dictation.Whisper`), through the one queue for GPU
  work (`Joseph.Dictation.GPU`), with a vocabulary prompt built from what
  Joseph knows (`Joseph.Dictation.Vocabulary`). Nothing is written to
  disk and the words are never logged.

  Dictation is on when `config :joseph, :dictation` has a `:whisper_url`
  (`JOSEPH_WHISPER_URL`, set by `services.joseph.dictation` in the NixOS
  module). The other keys:

    * `:llm_url`: the local model's `llama-server` (`JOSEPH_LLM_URL`), for
      the correction pass.
    * `:correction`: `"off"`, `"matcher"` or `"local"`
      (`JOSEPH_DICTATION_CORRECTION`, `"local"` by default).
    * `:claude`: the opt-in pass through Claude, `false` by default
      (`JOSEPH_DICTATION_CLAUDE`). Not built yet: turning it on changes
      nothing.
    * `:max_seconds`: the longest dictation, 120 by default.
    * `:language`: the language Whisper is told, `"en"` by default.
    * `:req_options`: options merged into every request to the engines,
      for tests.
  """

  alias Joseph.Dictation.{GPU, Vocabulary, Whisper}

  @sample_rate 16_000
  @bytes_per_second @sample_rate * 2

  @doc "The sample rate of the audio the page sends: 16 kHz."
  def sample_rate, do: @sample_rate

  @doc "Bytes in one second of the audio the page sends."
  def bytes_per_second, do: @bytes_per_second

  @doc "The settings, with their defaults filled in."
  def config do
    defaults = [
      whisper_url: nil,
      llm_url: nil,
      correction: "local",
      claude: false,
      max_seconds: 120,
      language: "en",
      req_options: []
    ]

    Keyword.merge(defaults, Application.get_env(:joseph, :dictation, []))
  end

  @doc "Whether dictation is set up on this server."
  def enabled?, do: is_binary(config()[:whisper_url]) and config()[:whisper_url] != ""

  @doc "The longest dictation, in seconds."
  def max_seconds, do: config()[:max_seconds]

  @doc """
  Turns `pcm` (16 kHz mono 16-bit little-endian) into text, with the
  vocabulary prompt for `context` (see `Joseph.Dictation.Vocabulary`).
  Silence comes back as `{:ok, ""}` without asking Whisper, which tends
  to make words up when it hears none.
  """
  def transcribe(pcm, context \\ %{}) when is_binary(pcm) do
    cond do
      not enabled?() ->
        {:error, :not_enabled}

      silent?(pcm) ->
        {:ok, ""}

      true ->
        prompt = Vocabulary.prompt(context)
        GPU.run(:final, fn -> Whisper.transcribe(pcm, prompt) end)
    end
  end

  # Under a third of a second, or no sample louder than about -36 dBFS.
  @quiet 500
  defp silent?(pcm) when byte_size(pcm) < div(@bytes_per_second, 3), do: true
  defp silent?(pcm), do: peak(pcm, 0) < @quiet

  defp peak(<<sample::little-signed-16, rest::binary>>, max) do
    if abs(sample) >= @quiet, do: abs(sample), else: peak(rest, max(abs(sample), max))
  end

  defp peak(_rest, max), do: max
end
