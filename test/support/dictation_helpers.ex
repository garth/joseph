defmodule Joseph.DictationHelpers do
  @moduledoc """
  Turns dictation on for a test, with a stub in place of whisper-server.
  Tests that use it cannot be async: the settings and the stub are shared
  by every process, because the channel's work runs in processes of its
  own.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "Turns dictation on with `overrides`, and back off when the test ends."
  def enable_dictation(overrides \\ []) do
    before = Application.get_env(:joseph, :dictation, [])

    Application.put_env(
      :joseph,
      :dictation,
      Keyword.merge(before, [whisper_url: "http://whisper.test"] ++ overrides)
    )

    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Application.put_env(:joseph, :dictation, before) end)
    :ok
  end

  @doc """
  Makes the stub answer every request to `/inference` with `text`, and
  sends the test each request's form fields as `{:whisper, fields}`.
  """
  def whisper_says(text) do
    test = self()

    Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
      send(test, {:whisper, conn.request_path, fields(conn, body)})
      Req.Test.json(conn, %{"text" => text})
    end)
  end

  # The form fields of a multipart body, by name. The file comes as its bytes.
  defp fields(conn, body) do
    [_, boundary] =
      Regex.run(~r/boundary="?([^";]+)"?/, Plug.Conn.get_req_header(conn, "content-type") |> hd())

    body
    |> String.split("--" <> boundary)
    |> Enum.flat_map(fn part ->
      case String.split(part, "\r\n\r\n", parts: 2) do
        [head, value] ->
          case Regex.run(~r/name="([^"]+)"/, head) do
            [_, name] -> [{name, String.trim_trailing(value, "\r\n")}]
            nil -> []
          end

        _ ->
          []
      end
    end)
    |> Map.new()
  end

  @doc "`seconds` of a 440 Hz tone, loud enough not to count as silence."
  def tone(seconds) do
    count = round(seconds * 16_000)

    for i <- 0..(count - 1), into: <<>> do
      <<round(8000 * :math.sin(2 * :math.pi() * 440 * i / 16_000))::little-signed-16>>
    end
  end

  @doc "`seconds` of silence."
  def silence(seconds), do: :binary.copy(<<0, 0>>, round(seconds * 16_000))

  @doc "Cuts PCM into frames of 100 ms, numbered from `first`."
  def frames(pcm, first \\ 0) do
    pcm
    |> chunks(3200)
    |> Enum.with_index(first)
    |> Enum.map(fn {chunk, n} -> <<n::32, chunk::binary>> end)
  end

  defp chunks(<<chunk::binary-size(3200), rest::binary>>, size), do: [chunk | chunks(rest, size)]
  defp chunks(<<>>, _size), do: []
  defp chunks(rest, _size), do: [rest]
end
