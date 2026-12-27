defmodule Joseph.Dictation.LiveInterimTest do
  # Live text on real engines: recordings stream through the dictation
  # channel in real time, a frame every 100 ms as from a page, once with
  # live text and once without, and the test prints what it measured. Run
  # it by hand with both servers on loopback and the recordings of
  # `Joseph.Dictation.LiveTest`:
  #
  #     JOSEPH_TEST_WHISPER_URL=http://127.0.0.1:8781 \
  #     JOSEPH_TEST_WHISPER_INTERIM_URL=http://127.0.0.1:8783 \
  #     JOSEPH_TEST_DICTATION_AUDIO=/path/to/audio \
  #     mix test --only whisper test/joseph/dictation/live_interim_test.exs
  #
  # It sends about one live pass a second and two final passes for each
  # recording, one after another.
  use ExUnit.Case, async: false

  import Phoenix.ChannelTest

  alias Joseph.Auth
  alias JosephWeb.{DictationChannel, UserSocket}

  @endpoint JosephWeb.Endpoint
  @moduletag :whisper
  @moduletag timeout: 900_000

  setup do
    # The test runs for minutes, longer than a sandbox owner may by default.
    owner =
      Ecto.Adapters.SQL.Sandbox.start_owner!(Joseph.Repo,
        shared: true,
        ownership_timeout: 900_000
      )

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
      Joseph.DataCase.await_write_lock()
    end)

    before = Application.get_env(:joseph, :dictation, [])
    on_exit(fn -> Application.put_env(:joseph, :dictation, before) end)

    "/login/link/" <> link = URI.parse(Auth.create_login_link().url).path
    {:ok, device, _token} = Auth.redeem_login_link(link, "Test browser")
    %{device: device}
  end

  defp configure(interim?) do
    Application.put_env(:joseph, :dictation,
      whisper_url: System.fetch_env!("JOSEPH_TEST_WHISPER_URL"),
      interim_url: System.fetch_env!("JOSEPH_TEST_WHISPER_INTERIM_URL"),
      interim: interim?,
      correction: "off",
      max_seconds: 120
    )
  end

  test "live text: how soon the first words come, what it costs, and the final text's wait",
       %{device: device} do
    audio = System.fetch_env!("JOSEPH_TEST_DICTATION_AUDIO")
    interim_port = URI.parse(System.fetch_env!("JOSEPH_TEST_WHISPER_INTERIM_URL")).port
    test = self()

    :telemetry.attach(
      "live-interim-test",
      [:finch, :request, :stop],
      fn _event, %{duration: duration}, %{request: request}, _config ->
        if request.port == interim_port,
          do: send(test, {:pass, System.convert_time_unit(duration, :native, :millisecond)})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("live-interim-test") end)

    names =
      audio
      |> Path.join("sentences.txt")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&(&1 |> String.split("|", parts: 2) |> hd()))

    recordings =
      for name <- names do
        <<"RIFF", _::little-32, "WAVE", chunks::binary>> =
          File.read!(Path.join(audio, name <> ".wav"))

        {name, data(chunks)}
      end

    # And all of them as one long dictation, with a pause between, for the
    # window that moves on.
    pause = Joseph.DictationHelpers.silence(0.5)
    all = recordings |> Enum.map(&elem(&1, 1)) |> Enum.intersperse(pause) |> IO.iodata_to_binary()

    rows =
      for {name, pcm} <- recordings ++ [{"all", all}] do
        configure(false)
        off = run(device, name <> "-off", pcm)
        configure(true)
        on = run(device, name <> "-on", pcm)
        {name, pcm, off, on}
      end

    IO.puts(
      "\nname  audio  speech  first words  passes  pass ms (median, max)  GPU share  final off  final on  restarts of settled text"
    )

    for {name, pcm, off, on} <- rows do
      seconds = byte_size(pcm) / 32_000
      sorted = Enum.sort(on.passes)
      median = if sorted == [], do: 0, else: Enum.at(sorted, div(length(sorted), 2))
      share = Enum.sum(on.passes) / (seconds * 1000)

      IO.puts(
        "#{name}  #{Float.round(seconds, 1)} s  #{on.onset} ms  #{on.first} ms  #{length(on.passes)}  " <>
          "#{median}, #{Enum.max(sorted, fn -> 0 end)}  #{round(share * 100)}%  " <>
          "#{off.final} ms  #{on.final} ms  #{on.unstable}"
      )

      IO.puts("    live:  #{on.last_live}\n    final: #{on.text}")
    end

    finals = fn key -> rows |> Enum.map(&elem(&1, key).final) |> Enum.sort() end
    IO.puts("final off, sorted: #{inspect(finals.(2))}")
    IO.puts("final on, sorted:  #{inspect(finals.(3))}")

    firsts = rows |> Enum.map(&elem(&1, 3).first) |> Enum.sort()
    IO.puts("first words after speech began, sorted: #{inspect(firsts)}")

    for {name, _pcm, _off, on} <- rows do
      assert on.unstable == 0, name
      assert on.first != nil, name
    end
  end

  # Streams `pcm` in real time and stops, as a page does. Returns when the
  # speech began (ms from the first frame), when the first live words came
  # (ms after the speech began), the live passes' durations, the final
  # text's wait from the stop, the text and how often settled text changed
  # other than by growing.
  defp run(device, id, pcm) do
    {:ok, socket} = connect(UserSocket, %{})

    {:ok, _reply, channel} =
      subscribe_and_join(socket, DictationChannel, "dictation:#{id}", %{
        "token" => DictationChannel.token(device.id)
      })

    frames = Joseph.DictationHelpers.frames(pcm)
    onset = 100 * Enum.find_index(frames, &loud?/1)
    started = System.monotonic_time(:millisecond)

    live =
      frames
      |> Enum.with_index()
      |> Enum.reduce([], fn {frame, n}, live ->
        push(channel, "audio", {:binary, frame})
        wait = started + (n + 1) * 100 - System.monotonic_time(:millisecond)
        collect(live, max(wait, 0), started)
      end)

    stopped = System.monotonic_time(:millisecond)
    push(channel, "stopping", %{})
    push(channel, "stop", %{"last" => length(frames) - 1})
    assert_push "final", %{text: text}, 60_000
    final = System.monotonic_time(:millisecond) - stopped
    live = collect(live, 0, started) |> Enum.reverse()

    passes =
      Stream.repeatedly(fn ->
        receive do
          {:pass, ms} -> ms
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(& &1)

    first =
      Enum.find_value(live, fn {at, payload} ->
        if payload.stable <> payload.tentative != "", do: at - onset
      end)

    unstable =
      live
      |> Enum.map(fn {_at, payload} -> payload.stable end)
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.count(fn [a, b] -> not String.starts_with?(b, a) end)

    last_live =
      case List.last(live) do
        {_at, payload} -> String.trim(payload.stable <> " [" <> payload.tentative <> "]")
        nil -> ""
      end

    Process.unlink(channel.channel_pid)
    ref = Process.monitor(channel.channel_pid)
    leave(channel)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    wait_until(fn -> Registry.lookup(Joseph.Dictation.Registry, device.id) == [] end)
    # A breath between dictations, as a person takes.
    Process.sleep(500)

    %{
      onset: onset,
      first: first,
      passes: passes,
      final: final,
      text: text,
      unstable: unstable,
      last_live: last_live
    }
  end

  defp collect(live, wait, started) do
    receive do
      %Phoenix.Socket.Message{event: "interim", payload: payload} ->
        collect([{System.monotonic_time(:millisecond) - started, payload} | live], 0, started)
    after
      wait -> live
    end
  end

  defp loud?(<<_n::32, pcm::binary>>) do
    samples = for <<s::little-signed-16 <- pcm>>, do: s * s
    :math.sqrt(Enum.sum(samples) / max(length(samples), 1)) >= 330
  end

  defp data(<<"data", size::little-32, pcm::binary-size(size), _::binary>>), do: pcm
  defp data(<<_id::binary-4, size::little-32, rest::binary>>), do: data(skip(rest, size))
  defp skip(rest, size), do: binary_part(rest, size, byte_size(rest) - size)

  defp wait_until(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries > 0 -> Process.sleep(20) && wait_until(fun, tries - 1)
      true -> flunk("timed out")
    end
  end
end
