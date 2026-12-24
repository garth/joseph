defmodule Joseph.Speech do
  @moduledoc """
  The voice Joseph's replies are read aloud in, made on this machine.

  A page that reads a reply posts its words a piece at a time to
  `/speech` (`JosephWeb.SpeechController`), and `speak/2` has
  `joseph-speech` (`nix/speech/joseph_speech.py`, which runs Piper) turn
  each piece into a WAV file. What is read and what is left out is the
  page's to say (`assets/js/speech_text.js`), and so is when to stop
  (`assets/js/read_aloud.js`).

  The words go in the body of a request over the loopback. Neither they
  nor the sound are logged, kept or cached here, and only the kind of a
  failure is written to the log. A redirect is not followed, since that
  would take the words to another address, and an answer of more than
  `most_bytes/0` is dropped as it comes in.

  The settings (`config :joseph, :speech`):

    * `:url`: where `joseph-speech` listens (`JOSEPH_SPEECH_URL`)
    * `:voices`: the names of the voices it has (`JOSEPH_SPEECH_VOICES`)
    * `:voice`: the one that reads until the user chooses another
      (`JOSEPH_SPEECH_VOICE`)
    * `:timeout`: how long one piece may take, 15 seconds. The service
      gives up a little sooner, so that a piece keeps its place in
      `Joseph.Speech.Limiter` for as long as the service works on it.

  Without an address or a voice there is no speech, and the page says so.
  The user's choice is one for the whole server, so that Joseph sounds
  the same on every device.
  """

  require Logger

  alias Joseph.Preferences
  alias Joseph.Speech.Limiter

  # The page sends pieces of 280 characters at most.
  @max_chars 1000

  # A little over the most the service answers (MOST_BYTES), some two
  # minutes of speech. The Android app takes as much (LONGEST_PIECE).
  @most_bytes 6_000_000

  @type error :: :off | :empty | :too_long | :busy | :failed

  @doc "The settings, with their defaults filled in."
  def config do
    Keyword.merge(
      [url: nil, voices: [], voice: nil, timeout: 15_000, req_options: []],
      Application.get_env(:joseph, :speech, [])
    )
  end

  @doc "Whether replies can be read in a voice of the server's."
  def available?, do: voice() != nil

  @doc "The names of the voices installed, or none without a service."
  def voices do
    config = config()
    if is_binary(config[:url]) and config[:url] != "", do: config[:voices], else: []
  end

  @doc """
  The name of the voice that reads: the user's choice while it is
  installed, then the configured one, then the first there is. `nil` when
  there is none.
  """
  def voice do
    voices = voices()
    Enum.find([Preferences.speech_voice(), config()[:voice]], List.first(voices), &(&1 in voices))
  end

  @doc "Saves the user's choice of voice. Returns `{:ok, name}` or `{:error, :unknown}`."
  def choose(name) do
    if name in voices() do
      Preferences.put_speech_voice(name)
      {:ok, name}
    else
      {:error, :unknown}
    end
  end

  @doc "A voice's name as the settings show it."
  def label(name),
    do: name |> String.split(["_", "-"], trim: true) |> Enum.map_join(" ", &capital/1)

  defp capital(word), do: String.upcase(String.first(word)) <> String.slice(word, 1..-1//1)

  @doc "The most characters `speak/2` takes."
  def max_chars, do: @max_chars

  @doc "The most bytes of sound `speak/2` takes from the service."
  def most_bytes, do: @most_bytes

  @doc """
  Reads `text` for the device with the id `device`. Returns `{:ok, wav}`
  or `{:error, reason}`: `:off` without a voice, `:empty` for nothing to
  say, `:too_long` for too many characters or for words the service finds
  too long to say, `:busy` when the device or the server is over its
  limits (`Joseph.Speech.Limiter`) or the service is taken up with others,
  and `:failed` when the service did not answer with sound.
  """
  @spec speak(String.t(), term()) :: {:ok, binary()} | {:error, error()}
  def speak(text, device) when is_binary(text) do
    voice = voice()
    chars = String.length(text)

    cond do
      voice == nil -> {:error, :off}
      not String.valid?(text) or String.trim(text) == "" -> {:error, :empty}
      chars > @max_chars -> {:error, :too_long}
      true -> Limiter.run(device, chars, fn -> request(text, voice) end)
    end
  end

  defp request(text, voice) do
    config = config()

    options =
      [
        url: String.trim_trailing(config[:url], "/") <> "/speak",
        params: [voice: voice],
        body: text,
        headers: [{"content-type", "text/plain; charset=utf-8"}],
        # The first is for each silence, the second for the whole answer.
        receive_timeout: config[:timeout],
        request_timeout: config[:timeout],
        connect_options: [timeout: 2_000],
        into: &collect/2,
        compressed: false,
        raw: true,
        decode_body: false,
        redirect: false,
        retry: false
      ]
      |> Keyword.merge(config[:req_options])

    case Req.post(options) do
      {:ok, %Req.Response{status: 200, body: <<"RIFF", _::binary>> = wav}} -> {:ok, wav}
      # Words with nothing to say in them, such as a picture character alone.
      {:ok, %Req.Response{status: 400}} -> {:error, :empty}
      {:ok, %Req.Response{status: 413}} -> {:error, :too_long}
      {:ok, %Req.Response{status: 503}} -> {:error, :busy}
      {:ok, %Req.Response{status: status}} -> failed("answered #{status}")
      {:error, _} -> failed("did not answer")
    end
  rescue
    _ -> failed("could not be asked")
  end

  defp collect({:data, data}, {request, response}) do
    body = response.body <> data

    if byte_size(body) > @most_bytes,
      do: {:halt, {request, %{response | body: ""}}},
      else: {:cont, {request, %{response | body: body}}}
  end

  defp failed(what) do
    Logger.warning("Reading aloud: the speech service #{what}")
    {:error, :failed}
  end
end
