defmodule Joseph.SpeechHelpers do
  @moduledoc """
  Turns speech made on the server on for a test, with a stub in place of
  `joseph-speech`. Tests that use it cannot be async: the settings, the
  stub and the limits are shared by every process.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Joseph.Speech

  @doc "A WAV file of `samples` silent samples."
  def wav(samples \\ 100) do
    data = :binary.copy(<<0, 0>>, samples)
    size = byte_size(data)

    <<"RIFF", 36 + size::little-32, "WAVE", "fmt ", 16::little-32, 1::little-16, 1::little-16,
      22_050::little-32, 44_100::little-32, 2::little-16, 16::little-16, "data", size::little-32,
      data::binary>>
  end

  @doc "Turns speech on with `overrides`, and back off when the test ends."
  def enable_speech(overrides \\ []) do
    before = Application.get_env(:joseph, :speech, [])

    settings = [
      url: "http://speech.test",
      voices: ["alba", "northern_english_male"],
      voice: "northern_english_male"
    ]

    Application.put_env(
      :joseph,
      :speech,
      before |> Keyword.merge(settings) |> Keyword.merge(overrides)
    )

    Req.Test.set_req_test_to_shared()
    Speech.Limiter.reset()

    on_exit(fn ->
      Application.put_env(:joseph, :speech, before)
      Speech.Limiter.reset()
    end)

    :ok
  end

  @doc """
  Has the stub answer every request with a WAV file, and sends the test
  each one as `{:spoken, voice, text}`.
  """
  def speech_answers(wav \\ wav()) do
    test = self()

    Req.Test.stub(Joseph.Speech.Engine, fn conn ->
      {:ok, text, conn} = Plug.Conn.read_body(conn)
      send(test, {:spoken, URI.decode_query(conn.query_string)["voice"], text})

      conn
      |> Plug.Conn.put_resp_content_type("audio/wav", nil)
      |> Plug.Conn.send_resp(200, wav)
    end)
  end
end
