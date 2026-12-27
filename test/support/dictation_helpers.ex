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
  sends the test each request's form fields as `{:whisper, fields}`. A
  list of texts is given one to a request, the last one from then on.
  """
  def whisper_says(texts) do
    test = self()
    texts = List.wrap(texts)
    passes = :counters.new(1, [])

    Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
      send(test, {:whisper, conn.request_path, fields(conn, body)})
      :counters.add(passes, 1, 1)
      text = Enum.at(texts, :counters.get(passes, 1) - 1, List.last(texts))
      Req.Test.json(conn, %{"text" => text})
    end)
  end

  @doc """
  A stub for both engines: the final pass (`whisper.test`) says `final`,
  and the live engine (`whisper-live.test`, which `enable_dictation/1`
  does not set) answers each pass with what `live` returns for its
  number, from 1: a text, which comes back as words a quarter of a second
  apart, or `{:hold, text}` to wait for `:go` from the test first. The
  test is sent `{:live_pass, n, fields, pid}` as each pass begins and
  `{:whisper, path, fields}` for each final pass. The turn model
  (`voice.test`) says `finished`, a probability.
  """
  def whisper_stub(final, live, finished \\ 0.5) do
    test = self()
    passes = :counters.new(1, [])

    Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
      fields = if conn.host != "voice.test", do: fields(conn, body)

      if conn.host == "voice.test" do
        Req.Test.json(conn, %{"probability" => finished})
      else
        engine(conn, fields, test, passes, final, live)
      end
    end)
  end

  defp engine(conn, fields, test, passes, final, live) do
    if conn.host == "whisper-live.test" do
      :counters.add(passes, 1, 1)
      n = :counters.get(passes, 1)
      send(test, {:live_pass, n, fields, self()})

      text =
        case live.(n) do
          {:hold, text} ->
            receive do
              :go -> text
            end

          text ->
            text
        end

      Req.Test.json(conn, verbose(text))
    else
      send(test, {:whisper, conn.request_path, fields})
      Req.Test.json(conn, %{"text" => final})
    end
  end

  # whisper-server's verbose_json, with its words as tokens.
  defp verbose(text) do
    words =
      text
      |> String.split()
      |> Enum.with_index()
      |> Enum.map(fn {word, i} ->
        %{"word" => " " <> word, "start" => i * 0.25, "end" => i * 0.25 + 0.2}
      end)

    %{"text" => text, "segments" => [%{"text" => text, "words" => words}]}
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
