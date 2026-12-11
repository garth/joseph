defmodule Joseph.Dictation.LiveTest do
  # Real transcription: recordings go through the dictation channel to a
  # whisper-server, as they do from a page. Run it by hand with a server
  # on loopback and a folder of recordings:
  #
  #     JOSEPH_TEST_WHISPER_URL=http://127.0.0.1:18781 \
  #     JOSEPH_TEST_DICTATION_AUDIO=/path/to/audio \
  #     mix test --only whisper
  #
  # The folder holds 16 kHz mono 16-bit WAV files and `sentences.txt`,
  # with a line `NAME|what was said` for each file NAME.wav.
  use Joseph.DataCase, async: false

  import Phoenix.ChannelTest

  alias Joseph.Auth
  alias JosephWeb.{DictationChannel, UserSocket}

  @endpoint JosephWeb.Endpoint
  @moduletag :whisper
  @moduletag timeout: 300_000

  setup do
    before = Application.get_env(:joseph, :dictation, [])

    Application.put_env(:joseph, :dictation,
      whisper_url: System.fetch_env!("JOSEPH_TEST_WHISPER_URL"),
      max_seconds: 120
    )

    on_exit(fn -> Application.put_env(:joseph, :dictation, before) end)

    path = Path.join(Joseph.Vault.dir(:dictation), "glossary.md")

    File.write!(
      path,
      Enum.map_join(
        ~w(Glühwein Domino's jalapeños HIIT khal vdirsyncer llama.cpp GGUF Vulkan Radeon),
        "\n",
        &"- #{&1}"
      )
    )

    on_exit(fn -> File.rm(path) end)

    "/login/link/" <> link = URI.parse(Auth.create_login_link().url).path
    {:ok, device, _token} = Auth.redeem_login_link(link, "Test browser")
    %{device: device}
  end

  test "recordings come back as text through the channel", %{device: device} do
    audio = System.fetch_env!("JOSEPH_TEST_DICTATION_AUDIO")

    sentences =
      audio
      |> Path.join("sentences.txt")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&String.split(&1, "|", parts: 2))

    results =
      for [name, said] <- sentences do
        <<"RIFF", _::little-32, "WAVE", chunks::binary>> =
          File.read!(Path.join(audio, name <> ".wav"))

        pcm = data(chunks)

        {:ok, socket} = connect(UserSocket, %{})

        {:ok, _reply, channel} =
          subscribe_and_join(socket, DictationChannel, "dictation:#{name}", %{
            "token" => DictationChannel.token(device.id)
          })

        frames = Joseph.DictationHelpers.frames(pcm)
        for frame <- frames, do: push(channel, "audio", {:binary, frame})
        started = System.monotonic_time(:millisecond)
        ref = push(channel, "stop", %{"last" => length(frames) - 1})
        assert_reply ref, :ok
        assert_push "final", %{text: text}, 60_000
        took = System.monotonic_time(:millisecond) - started

        IO.puts(
          "#{name} #{byte_size(pcm) / 32_000}s audio, #{took} ms\n  said:  #{said}\n  heard: #{text}"
        )

        Process.unlink(channel.channel_pid)
        ref = Process.monitor(channel.channel_pid)
        leave(channel)
        assert_receive {:DOWN, ^ref, :process, _pid, _reason}
        wait_until(fn -> Registry.lookup(Joseph.Dictation.Registry, device.id) == [] end)
        {name, said, text}
      end

    # Most words come through. Names are what the correction pass is for,
    # and a sentence of spelt-out letters is harder still.
    shares =
      for {name, said, heard} <- results do
        said = words(said)
        common = MapSet.size(MapSet.intersection(MapSet.new(said), MapSet.new(words(heard))))
        share = common / length(said)
        assert share >= 0.3, "#{name}: #{heard}"
        share
      end

    assert Enum.sum(shares) / length(shares) >= 0.8
  end

  test "a full prompt still keeps its first terms", %{device: device} do
    audio = System.fetch_env!("JOSEPH_TEST_DICTATION_AUDIO")

    names =
      ~w(vdirsyncer Kubernetes Grafana Prometheus Terraform Ansible Jenkins Elasticsearch Kibana Logstash
      Cassandra MongoDB PostgreSQL Redis RabbitMQ Kafka Zookeeper Consul Vault Nomad Traefik Caddy Nginx HAProxy
      Varnish Memcached Sentry Datadog Splunk Grafana Loki Tempo Mimir Thanos Cortex Jaeger Zipkin Envoy Istio
      Linkerd Cilium Calico Flannel Weave Rancher Portainer Harbor Quay Gitea Forgejo Woodpecker Drone)

    path = Path.join(Joseph.Vault.dir(:dictation), "glossary.md")
    File.write!(path, Enum.map_join(names, "\n", &"- #{&1}"))

    prompt = Joseph.Dictation.Vocabulary.prompt()
    assert String.length(prompt) > 350
    assert prompt =~ "about vdirsyncer,"

    <<"RIFF", _::little-32, "WAVE", chunks::binary>> = File.read!(Path.join(audio, "W6.wav"))
    {:ok, socket} = connect(UserSocket, %{})

    {:ok, _reply, channel} =
      subscribe_and_join(socket, DictationChannel, "dictation:long", %{
        "token" => DictationChannel.token(device.id)
      })

    frames = Joseph.DictationHelpers.frames(data(chunks))
    for frame <- frames, do: push(channel, "audio", {:binary, frame})
    push(channel, "stop", %{"last" => length(frames) - 1})
    assert_push "final", %{text: text}, 60_000
    IO.puts("full prompt (#{String.length(prompt)} letters): #{text}")
    assert text =~ "vdirsyncer"
  end

  defp wait_until(fun) do
    unless fun.() do
      Process.sleep(5)
      wait_until(fun)
    end
  end

  defp data(<<"data", size::little-32, pcm::binary-size(size), _::binary>>), do: pcm

  defp data(<<_id::binary-4, size::little-32, rest::binary>>),
    do: data(binary_part(rest, size + rem(size, 2), byte_size(rest) - size - rem(size, 2)))

  defp words(text),
    do: text |> String.downcase() |> String.split(~r/[^\p{L}\p{N}']+/u, trim: true)
end
