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
    * `:llm_restart_file` and `:whisper_restart_file`: files to write
      when the local model or Whisper needs a restart
      (`JOSEPH_LLM_RESTART_FILE`, `JOSEPH_WHISPER_RESTART_FILE`); see
      `request_restart/1`.
    * `:correction`: `"off"`, `"matcher"` or `"local"`
      (`JOSEPH_DICTATION_CORRECTION`, `"local"` by default).
    * `:claude`: the opt-in pass through Claude, `false` by default
      (`JOSEPH_DICTATION_CLAUDE`). Not built yet: turning it on changes
      nothing.
    * `:interim_url`: a second `whisper-server` with a small model, for
      live text while the user speaks (`JOSEPH_WHISPER_INTERIM_URL`).
      Without it there is no live text: see `interim?/0`.
    * `:interim`: whether to show live text, `true` by default
      (`JOSEPH_DICTATION_INTERIM`).
    * `:interim_every`: milliseconds of new audio between live passes,
      1000 by default (`JOSEPH_DICTATION_INTERIM_EVERY`).
    * `:max_seconds`: the longest dictation, 120 by default.
    * `:language`: the language Whisper is told, `"en"` by default.
    * `:turn_url`, `:turn` and the other `:turn_*` keys: the end of
      speech in a dictation that a pause ends (`JOSEPH_VOICE_URL`,
      `JOSEPH_DICTATION_TURN`); see `Joseph.Dictation.Turn`.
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
      llm_restart_file: nil,
      whisper_restart_file: nil,
      correction: "local",
      claude: false,
      interim_url: nil,
      interim: true,
      interim_every: 1000,
      max_seconds: 120,
      language: "en",
      turn_url: nil,
      turn: "shadow",
      turn_finished: 0.8,
      turn_unfinished: 0.3,
      turn_short_ms: 600,
      turn_long_ms: 3000,
      turn_timeout: 400,
      req_options: []
    ]

    Keyword.merge(defaults, Application.get_env(:joseph, :dictation, []))
  end

  @doc """
  The correction backend in effect: `"off"`, `"matcher"` or `"local"`.
  `"local"`, the default, needs the local model's address, and is `"off"`
  without one. `"matcher"` needs none. See `Joseph.Dictation.Correction`.
  """
  def correction do
    config = config()

    case config[:correction] do
      "local" ->
        if is_binary(config[:llm_url]) and config[:llm_url] != "", do: "local", else: "off"

      "matcher" ->
        "matcher"

      _ ->
        "off"
    end
  end

  @restart_every 120

  @doc """
  Asks for an engine's service to be restarted (`:llm` for `joseph-llm`,
  `:whisper` for `joseph-whisper`), by writing the file its
  `*_restart_file` setting names, which a systemd path unit watches. It
  asks at most once in two minutes for each engine, and returns whether it
  asked.
  """
  def request_restart(engine) when engine in [:llm, :whisper] do
    now = System.monotonic_time(:second)
    last = :persistent_term.get({__MODULE__, :restarted, engine}, nil)
    file = config()[:"#{engine}_restart_file"]

    if is_binary(file) and file != "" and (last == nil or now - last >= @restart_every) do
      :persistent_term.put({__MODULE__, :restarted, engine}, now)
      File.write(file, DateTime.to_iso8601(DateTime.utc_now()))
      true
    else
      false
    end
  end

  @doc "Whether dictation is set up on this server."
  def enabled?, do: is_binary(config()[:whisper_url]) and config()[:whisper_url] != ""

  @doc """
  Whether the page is shown live text while the user speaks: dictation is
  on, `:interim` is not `false` and there is a live engine
  (`:interim_url`). Live passes never go to the final pass's
  `whisper-server`: it finishes a pass it has started even when the
  caller has gone, so one in flight when the user stopped would hold up
  the final text by up to a second.
  """
  def interim? do
    config = config()

    enabled?() and config[:interim] != false and is_binary(config[:interim_url]) and
      config[:interim_url] != ""
  end

  @doc """
  One live pass over `pcm`, the part of the dictation not yet settled,
  with `prompt` as Whisper's prompt: `{:ok, words}` with each word's
  times in seconds from the start of `pcm` (see
  `Joseph.Dictation.Whisper.words/3`). It goes through the GPU queue as
  `:interim`, so it is refused with `{:error, :busy}` while anything else
  runs there or waits, and silence is `{:ok, []}` without a pass.
  """
  @interim_timeout 15_000
  def interim(pcm, prompt) when is_binary(pcm) do
    if silent?(pcm) do
      {:ok, []}
    else
      url = config()[:interim_url]
      GPU.run(:interim, fn -> Whisper.words(pcm, prompt, url) end, @interim_timeout)
    end
  end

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
        # The wait in the queue counts too: a minute more than Whisper's own.
        GPU.run(:final, fn -> Whisper.transcribe(pcm, prompt) end, Whisper.timeout(pcm) + 60_000)
    end
  end

  # Under a third of a second, or fewer than three 20 ms windows louder
  # than about -40 dBFS (root mean square): a click or two is still
  # silence, and a single word has many more.
  @quiet 330
  @window 640
  @loud_windows 3
  defp silent?(pcm) when byte_size(pcm) < div(@bytes_per_second, 3), do: true
  defp silent?(pcm), do: loud_windows(pcm, 0) < @loud_windows

  defp loud_windows(_pcm, @loud_windows), do: @loud_windows

  defp loud_windows(<<window::binary-size(@window), rest::binary>>, count),
    do: loud_windows(rest, if(rms(window) >= @quiet, do: count + 1, else: count))

  defp loud_windows(_rest, count), do: count

  defp rms(window) do
    sum =
      for <<sample::little-signed-16 <- window>>, reduce: 0, do: (acc -> acc + sample * sample)

    :math.sqrt(sum / div(byte_size(window), 2))
  end
end
