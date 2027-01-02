defmodule JosephWeb.DictationChannelTest do
  use Joseph.DataCase, async: false

  import Phoenix.ChannelTest
  import Joseph.DictationHelpers

  alias Joseph.Auth
  alias JosephWeb.{DictationChannel, UserSocket}

  @endpoint JosephWeb.Endpoint

  setup do
    enable_dictation(max_seconds: 3)
    "/login/link/" <> link = URI.parse(Auth.create_login_link().url).path
    {:ok, device, _token} = Auth.redeem_login_link(link, "Test browser")
    {:ok, socket} = connect(UserSocket, %{})
    %{device: device, socket: socket}
  end

  defp start(socket, device, params \\ %{}),
    do: start_as(socket, device, Ecto.UUID.generate(), params)

  # A recording keeps its ID for every connection it makes.
  defp start_as(socket, device, id, params) do
    params = Map.merge(%{"token" => DictationChannel.token(device.id)}, params)
    subscribe_and_join(socket, DictationChannel, "dictation:#{id}", params)
  end

  defp send_frames(channel, frames) do
    for frame <- frames, do: push(channel, "audio", {:binary, frame})
  end

  describe "joining" do
    test "needs a token for a device that is still logged in", %{socket: socket, device: device} do
      assert {:error, %{reason: "unauthorised"}} = start(socket, device, %{"token" => "nonsense"})

      assert {:error, %{reason: "unauthorised"}} =
               subscribe_and_join(socket, DictationChannel, "dictation:x", %{})

      # A token of the terminal's is not one of dictation's.
      terminal = JosephWeb.TerminalChannel.token(device.id, device.id)
      assert {:error, %{reason: "unauthorised"}} = start(socket, device, %{"token" => terminal})

      :ok = Auth.revoke_device(device.id)
      assert {:error, %{reason: "unauthorised"}} = start(socket, device)
    end

    test "refuses a token older than five minutes", %{socket: socket, device: device} do
      old =
        Phoenix.Token.sign(@endpoint, "dictation", device.id,
          signed_at: System.system_time(:second) - 301
        )

      assert {:error, %{reason: "unauthorised"}} = start(socket, device, %{"token" => old})
    end

    test "a device has one dictation at a time: a new one replaces the one before",
         %{socket: socket, device: device} do
      assert {:ok, %{sample_rate: 16_000, max_seconds: 3}, first} = start(socket, device)
      Process.unlink(first.channel_pid)
      ref = Process.monitor(first.channel_pid)

      assert {:ok, _reply, _second} = start(socket, device)
      assert_push "error", %{reason: "replaced"}
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      assert [{_pid, _id}] = Registry.lookup(Joseph.Dictation.Registry, device.id)
    end

    test "a recording that joins again takes the place of its own earlier connection",
         %{socket: socket, device: device} do
      # After a silent drop the server's half lives on for a while.
      id = Ecto.UUID.generate()
      assert {:ok, _reply, first} = start_as(socket, device, id, %{})
      Process.unlink(first.channel_pid)
      ref = Process.monitor(first.channel_pid)

      assert {:ok, _reply, second} = start_as(socket, device, id, %{"again" => true})
      assert_push "error", %{reason: "replaced"}
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
      assert [{pid, ^id}] = Registry.lookup(Joseph.Dictation.Registry, device.id)
      assert pid == second.channel_pid
    end

    test "a recording that joins again never takes another dictation's place",
         %{socket: socket, device: device} do
      # The device has started a dictation since the recording lost its
      # connection, in another tab.
      assert {:ok, _reply, open} = start(socket, device)
      ref = Process.monitor(open.channel_pid)

      assert {:error, %{reason: "busy"}} = start(socket, device, %{"again" => true})
      refute_push "error", _
      refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 50
      assert [{pid, _id}] = Registry.lookup(Joseph.Dictation.Registry, device.id)
      assert pid == open.channel_pid
    end

    test "a recording that joins again finds the device free when its old connection has gone",
         %{socket: socket, device: device} do
      assert {:ok, _reply, _channel} = start(socket, device, %{"again" => true})
    end

    test "a new dictation gets the device although another join replaced the old one first",
         %{socket: socket, device: device} do
      test = self()
      registry = Joseph.Dictation.Registry

      # A join that takes the old dictation's place a moment before the new
      # one's does.
      rival =
        spawn(fn ->
          receive do
            {:register, old} ->
              {:ok, _owner} = Registry.register(registry, device.id, "rival")
              send(old, :registered)
          end

          receive do
            :replaced -> send(test, :rival_replaced)
          end
        end)

      spawn(fn ->
        {:ok, _owner} = Registry.register(registry, device.id, "old")
        send(test, :ready)

        receive do
          :replaced -> Registry.unregister(registry, device.id)
        end

        send(rival, {:register, self()})

        receive do
          :registered -> :ok
        end
      end)

      assert_receive :ready
      assert {:ok, _reply, channel} = start(socket, device)
      assert_received :rival_replaced
      assert [{pid, _id}] = Registry.lookup(registry, device.id)
      assert pid == channel.channel_pid
    end
  end

  test "logging the device out ends an open dictation", %{socket: socket, device: device} do
    {:ok, _reply, channel} = start(socket, device)
    Process.unlink(channel.channel_pid)
    ref = Process.monitor(channel.channel_pid)
    send_frames(channel, frames(tone(0.5)))

    :ok = Auth.revoke_device(device.id)
    assert_push "error", %{reason: "unauthorised"}
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}
  end

  test "a logout whose broadcast never came is found out by the next look",
       %{socket: socket, device: device} do
    channel = JosephWeb.DictationChannel
    Application.put_env(:joseph, channel, recheck: 30)
    on_exit(fn -> Application.delete_env(:joseph, channel) end)
    {:ok, _reply, dictation} = start(socket, device)
    Process.unlink(dictation.channel_pid)
    ref = Process.monitor(dictation.channel_pid)
    refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 100

    device |> Ecto.Changeset.change(revoked_at: DateTime.utc_now()) |> Joseph.Repo.update!()
    assert_push "error", %{reason: "unauthorised"}, 1_000
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}
  end

  test "a device that was not used for 30 days is refused, and loses what it had open",
       %{socket: socket, device: device} do
    channel = JosephWeb.DictationChannel
    Application.put_env(:joseph, channel, recheck: 30)
    on_exit(fn -> Application.delete_env(:joseph, channel) end)
    Joseph.DeviceHelpers.almost_unused(device)
    {:ok, _reply, dictation} = start(socket, device)
    assert Joseph.DeviceHelpers.just_used?(device)
    Process.unlink(dictation.channel_pid)
    ref = Process.monitor(dictation.channel_pid)

    Joseph.DeviceHelpers.almost_unused(device)
    refute_receive {:DOWN, ^ref, :process, _pid, _reason}, 150
    assert Joseph.DeviceHelpers.just_used?(device)

    Joseph.DeviceHelpers.unused(device)
    assert_receive {:DOWN, ^ref, :process, _pid, :normal}, 1_000
    assert {:error, %{reason: "unauthorised"}} = start(socket, device)
  end

  describe "a dictation" do
    test "is sent to Whisper with the vocabulary prompt when it stops", %{
      socket: socket,
      device: device
    } do
      whisper_says(" Ask Joseph to run nixos-rebuild switch.\n Then check LiveView.\n")
      {:ok, _reply, channel} = start(socket, device)

      frames = frames(tone(1.5))
      send_frames(channel, frames)
      assert_push "ack", %{upto: 9}

      ref = push(channel, "stop", %{"last" => length(frames) - 1})
      assert_reply ref, :ok

      assert_push "final",
                  %{text: "Ask Joseph to run nixos-rebuild switch. Then check LiveView."},
                  2000

      assert_received {:whisper, "/inference", fields}

      assert fields["response_format"] == "json"
      assert fields["language"] == "en"
      assert fields["prompt"] =~ ~r/^A message to Joseph about .*nixos-rebuild/
      assert <<"RIFF", _::32, "WAVE", _::binary>> = wav = fields["file"]
      assert byte_size(wav) == 44 + 1.5 * 32_000
    end

    test "the raw text comes first, then the corrections, and the device may start again meanwhile",
         %{socket: socket, device: device} do
      enable_dictation(max_seconds: 3, correction: "matcher")
      whisper_says("check the live view page")
      {:ok, _reply, channel} = start(socket, device)

      frames = frames(tone(0.5))
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})

      assert_push "final", %{text: "check the live view page", correcting: true}, 2000
      assert_push "corrections", %{text: "check the LiveView page", changes: changes}, 2000
      assert [%{from: "live view", to: "LiveView", at: 10, by: "matcher"}] = changes
      assert Registry.lookup(Joseph.Dictation.Registry, device.id) == []
    end

    @tag :capture_log
    test "when the local model gives NaN, the raw text still comes, then the matcher's fixes alone",
         %{socket: socket, device: device} do
      file = Path.join(System.tmp_dir!(), "llm-restart-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(file) end)
      :persistent_term.erase({Joseph.Dictation, :restarted, :llm})

      enable_dictation(
        max_seconds: 3,
        correction: "local",
        llm_url: "http://llm.test",
        llm_restart_file: file
      )

      Req.Test.stub(Joseph.Dictation.Engines, fn
        %{request_path: "/inference"} = conn ->
          Req.Test.json(conn, %{"text" => "check the live view page and the fable model"})

        conn ->
          conn
          |> Plug.Conn.put_status(500)
          |> Req.Test.json(%{
            error: %{
              message:
                "got exception: Unexpected empty grammar stack after accepting piece: G (38)"
            }
          })
      end)

      {:ok, _reply, channel} = start(socket, device)
      frames = frames(tone(0.5))
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})

      assert_push "final",
                  %{text: "check the live view page and the fable model", correcting: true},
                  2000

      assert_push "corrections", %{text: text, changes: changes}, 2000
      assert text == "check the LiveView page and the fable model"
      assert [%{from: "live view", to: "LiveView", by: "matcher"}] = changes
      assert File.exists?(file)
    end

    test "a broken text is not the end: the same audio goes to Whisper once more",
         %{socket: socket, device: device} do
      file = Path.join(System.tmp_dir!(), "whisper-restart-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(file) end)
      :persistent_term.erase({Joseph.Dictation, :restarted, :whisper})
      enable_dictation(max_seconds: 3, correction: "off", whisper_restart_file: file)

      whisper_says(["!!!!!!!!!!!!!!!!", " Why does it rain?\n"])
      {:ok, _reply, channel} = start(socket, device)
      frames = frames(tone(0.5))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send_frames(channel, frames)
          push(channel, "stop", %{"last" => length(frames) - 1})
          assert_push "final", %{text: "Why does it rain?"}, 2000
        end)

      assert log =~ "refused as broken (16 characters for 0.5 s of audio); trying the same audio"
      refute log =~ "!!!!"
      refute_push "error", _, 100
      assert_received {:whisper, "/inference", first}
      assert_received {:whisper, "/inference", ^first}
      refute_received {:whisper, _path, _fields}
      refute File.exists?(file)
    end

    @tag :capture_log
    test "refuses Whisper's text when it looks like a broken GPU's twice, and asks for a restart",
         %{socket: socket, device: device} do
      file = Path.join(System.tmp_dir!(), "whisper-restart-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(file) end)
      :persistent_term.erase({Joseph.Dictation, :restarted, :whisper})
      enable_dictation(max_seconds: 3, correction: "off", whisper_restart_file: file)

      whisper_says("GGGGGGGGGGGGGGGGGGGG")
      {:ok, _reply, channel} = start(socket, device)
      frames = frames(tone(0.5))
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})
      assert_push "error", %{reason: "garbled"}, 2000
      refute_push "final", _, 100
      assert File.exists?(file)
      for _pass <- 1..2, do: assert_received({:whisper, "/inference", _fields})
      refute_received {:whisper, _path, _fields}

      # A loop is refused as well, with no second pass and no restart.
      File.rm!(file)
      :persistent_term.erase({Joseph.Dictation, :restarted, :whisper})
      whisper_says(String.duplicate("thank you ", 8))
      {:ok, _reply, channel} = start(socket, device)
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})
      assert_push "error", %{reason: "garbled"}, 2000
      assert_received {:whisper, "/inference", _fields}
      refute_received {:whisper, _path, _fields}
      refute File.exists?(file)
    end

    test "with no correction pass the final text is all", %{socket: socket, device: device} do
      enable_dictation(max_seconds: 3, correction: "off")
      whisper_says("check the live view page")
      {:ok, _reply, channel} = start(socket, device)
      frames = frames(tone(0.5))
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})

      assert_push "final", %{text: "check the live view page", correcting: false}, 2000
      refute_push "corrections", _, 300
    end

    test "puts the name of the task being looked at first in the prompt", %{
      socket: socket,
      device: device
    } do
      whisper_says("ok")
      session = Joseph.SessionHelpers.create_session(%{name: "Fix the Glühwein recipe"})
      {:ok, _reply, channel} = start(socket, device, %{"session" => session.id})

      frames = frames(tone(1))
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})

      assert_push "final", %{text: "ok"}, 2000

      assert_received {:whisper, _path,
                       %{"prompt" => "A message to Joseph about Fix the Glühwein recipe, " <> _}}
    end

    test "of silence comes back empty without asking Whisper", %{socket: socket, device: device} do
      whisper_says("Thank you.")
      {:ok, _reply, channel} = start(socket, device)

      frames = frames(silence(1))
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})

      assert_push "final", %{text: ""}, 2000
      refute_received {:whisper, _, _}
    end

    test "ignores a frame it already has", %{socket: socket, device: device} do
      whisper_says("ok")
      {:ok, _reply, channel} = start(socket, device)
      [first, second | _] = frames = frames(tone(0.5))

      send_frames(channel, [first, second, first | Enum.drop(frames, 2)])
      ref = push(channel, "stop", %{"last" => length(frames) - 1})
      assert_reply ref, :ok

      assert_push "final", %{text: "ok"}, 2000
      assert_received {:whisper, _path, %{"file" => wav}}
      assert byte_size(wav) == 44 + 0.5 * 32_000
    end

    test "refuses to stop before every frame has come", %{socket: socket, device: device} do
      {:ok, _reply, channel} = start(socket, device)
      send_frames(channel, Enum.take(frames(tone(0.5)), 3))

      ref = push(channel, "stop", %{"last" => 4})
      assert_reply ref, :error, %{reason: "frames_missing", upto: 2}
    end

    test "ends when a frame is missed", %{socket: socket, device: device} do
      {:ok, _reply, channel} = start(socket, device)
      Process.unlink(channel.channel_pid)
      [first, _second, third] = Enum.take(frames(tone(0.5)), 3)

      send_frames(channel, [first, third])
      assert_push "error", %{reason: "frames_missing"}
      assert_closed()
    end

    test "at its longest, transcribes what it has and takes no more", %{
      socket: socket,
      device: device
    } do
      whisper_says("all of it")
      {:ok, _reply, channel} = start(socket, device)

      send_frames(channel, frames(tone(3.1)))
      assert_push "limit", %{}
      assert_push "final", %{text: "all of it"}, 2000
      assert_received {:whisper, _path, %{"file" => wav}}
      assert byte_size(wav) == 44 + 3 * 32_000

      # The page's own stop comes late, and is answered all the same.
      ref = push(channel, "stop", %{"last" => 30})
      assert_reply ref, :ok
    end

    test "ends when tiny frames would fill it", %{socket: socket, device: device} do
      {:ok, _reply, channel} = start(socket, device)
      Process.unlink(channel.channel_pid)

      tiny = for n <- 0..60, do: <<n::32, 1000::little-16>>
      send_frames(channel, tiny)
      assert_push "error", %{reason: "too_long"}
      assert_closed()
    end

    test "says so when Whisper fails or takes too long", %{socket: socket, device: device} do
      Req.Test.stub(Joseph.Dictation.Engines, &Plug.Conn.send_resp(&1, 500, "failed"))
      {:ok, _reply, channel} = start(socket, device)
      frames = frames(tone(0.5))
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})
      assert_push "error", %{reason: "engine_failed"}, 2000

      Req.Test.stub(Joseph.Dictation.Engines, &Req.Test.transport_error(&1, :timeout))
      {:ok, _reply, channel} = start(socket, device)
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})
      assert_push "error", %{reason: "timeout"}, 2000
    end

    test "a click in silence is still silence", %{socket: socket, device: device} do
      whisper_says("Thank you.")
      {:ok, _reply, channel} = start(socket, device)

      click =
        silence(0.5) <> <<30_000::little-signed-16, -30_000::little-signed-16>> <> silence(0.5)

      frames = frames(click)
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})

      assert_push "final", %{text: ""}, 2000
      refute_received {:whisper, _, _}
    end

    test "refuses audio that comes much faster than speech", %{socket: socket, device: device} do
      enable_dictation(max_seconds: 120)
      {:ok, _reply, channel} = start(socket, device)
      Process.unlink(channel.channel_pid)

      send_frames(channel, frames(tone(11)))
      assert_push "error", %{reason: "too_fast"}
      assert_closed()
    end

    test "takes at once the recording of a page that joins again after a drop",
         %{socket: socket, device: device} do
      enable_dictation(max_seconds: 120)
      whisper_says("all of it")
      {:ok, _reply, channel} = start(socket, device, %{"again" => true})

      frames = frames(tone(25))
      send_frames(channel, frames)
      ref = push(channel, "stop", %{"last" => length(frames) - 1})
      assert_reply ref, :ok

      assert_push "final", %{text: "all of it"}, 2000
      assert_received {:whisper, _path, %{"file" => wav}}
      assert byte_size(wav) == 44 + 25 * 32_000
    end

    test "a join that does not say it joins again gets no more room",
         %{socket: socket, device: device} do
      enable_dictation(max_seconds: 120)

      for again <- [false, "true", 1, nil] do
        {:ok, _reply, channel} = start(socket, device, %{"again" => again})
        Process.unlink(channel.channel_pid)

        send_frames(channel, frames(tone(11)))
        assert_push "error", %{reason: "too_fast"}
        assert_closed()
      end
    end

    test "a recording that joins again gets no more than a dictation may be",
         %{socket: socket, device: device} do
      enable_dictation(max_seconds: 20)
      whisper_says("twenty seconds")
      {:ok, _reply, channel} = start(socket, device, %{"again" => true})

      send_frames(channel, frames(tone(25)))
      assert_push "limit", %{}
      assert_push "final", %{text: "twenty seconds"}, 2000
      assert_received {:whisper, _path, %{"file" => wav}}
      assert byte_size(wav) == 44 + 20 * 32_000
    end

    test "refuses a frame that is not 16-bit audio", %{socket: socket, device: device} do
      {:ok, _reply, channel} = start(socket, device)
      Process.unlink(channel.channel_pid)

      push(channel, "audio", {:binary, <<0::32, 1, 2, 3>>})
      assert_push "error", %{reason: "bad_frame"}
      assert_closed()
    end

    test "can be cancelled, and its audio goes", %{socket: socket, device: device} do
      whisper_says("never")
      {:ok, _reply, channel} = start(socket, device)
      Process.unlink(channel.channel_pid)
      send_frames(channel, frames(tone(0.5)))

      ref = push(channel, "cancel", %{})
      assert_reply ref, :ok
      assert_closed()
      refute_received {:whisper, _, _}
    end

    test "says so when the engine cannot be reached", %{socket: socket, device: device} do
      Req.Test.stub(Joseph.Dictation.Engines, &Req.Test.transport_error(&1, :econnrefused))
      {:ok, _reply, channel} = start(socket, device)
      Process.unlink(channel.channel_pid)

      frames = frames(tone(0.5))
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})

      assert_push "error", %{reason: "engine_down"}, 2000
    end

    test "stops its work when the socket ends it for a second join of its topic",
         %{socket: socket, device: device} do
      test = self()

      # Whisper is at work and does not answer.
      Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
        send(test, {:working, self()})

        receive do
          :go -> Req.Test.json(conn, %{"text" => "never"})
        end
      end)

      {:ok, _reply, channel} = start(socket, device)
      Process.unlink(channel.channel_pid)
      frames = frames(tone(0.5))
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})
      assert_receive {:working, worker}, 2000
      ref = Process.monitor(worker)

      # What Phoenix.Socket does to the channel a topic already has.
      Process.exit(channel.channel_pid, {:shutdown, :duplicate_join})
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1000
    end

    test "a crash while it holds audio logs none of it", %{socket: socket, device: device} do
      {:ok, _reply, channel} = start(socket, device)
      Process.unlink(channel.channel_pid)
      ref = Process.monitor(channel.channel_pid)
      [first, second | _rest] = frames(tone(0.5))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          push(channel, "audio", {:binary, first})
          # The next frame's sum fails.
          :sys.replace_state(channel.channel_pid, &Phoenix.Socket.assign(&1, :bytes, :broken))
          push(channel, "audio", {:binary, second})
          assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1000
        end)

      # Joseph.CrashLog writes the report: the error's name and where it
      # was, without the message that came last or the channel's state.
      assert log =~ "terminating"
      refute log =~ "Last message"
      refute log =~ "State"
      refute log =~ "frames"
      refute log =~ "<<"
    end

    test "is not transcribed for a device revoked while it spoke", %{
      socket: socket,
      device: device
    } do
      whisper_says("never")
      {:ok, _reply, channel} = start(socket, device)
      Process.unlink(channel.channel_pid)

      frames = frames(tone(0.5))
      send_frames(channel, frames)
      :ok = Auth.revoke_device(device.id)
      push(channel, "stop", %{"last" => length(frames) - 1})

      assert_push "error", %{reason: "unauthorised"}
      refute_received {:whisper, _, _}
    end
  end

  describe "live text" do
    setup do
      enable_dictation(
        max_seconds: 10,
        correction: "off",
        interim_url: "http://whisper-live.test",
        interim_every: 500
      )
    end

    test "is off without a live engine, or when turned off", %{socket: socket, device: device} do
      enable_dictation(max_seconds: 10, correction: "off", interim_url: nil)
      whisper_stub("done", fn _n -> "never" end)
      assert {:ok, %{interim: false}, channel} = start(socket, device)
      send_frames(channel, frames(tone(2)))
      refute_receive {:live_pass, _, _, _}, 200

      enable_dictation(interim_url: "http://whisper-live.test", interim: false)
      assert {:ok, %{interim: false}, _channel} = start(socket, device)
    end

    test "comes while the user speaks, settles what two passes agree on, and ends before the final text",
         %{socket: socket, device: device} do
      whisper_stub("Ask Joseph to run nixos-rebuild switch.", fn
        1 -> "Ask Joseph to write."
        2 -> "Ask Joseph to run NixOS"
        _ -> "Ask Joseph to run NixOS rebuild"
      end)

      assert {:ok, %{interim: true}, channel} = start(socket, device)
      pcm = tone(1.6)

      [first, second, third] =
        for range <- [0..4, 5..9, 10..15], do: Enum.slice(frames(pcm), range)

      send_frames(channel, first)
      assert_receive {:live_pass, 1, fields, _pid}, 1000
      assert fields["response_format"] == "verbose_json"
      assert fields["temperature_inc"] == "0"
      assert fields["prompt"] =~ ~r/^A message to Joseph about/
      assert byte_size(fields["file"]) == 44 + 0.5 * 32_000
      assert_push "interim", %{seq: 1, stable: "", tentative: "Ask Joseph to write."}, 1000

      send_frames(channel, second)
      assert_receive {:live_pass, 2, _fields, _pid}, 1000
      assert_push "interim", %{seq: 2, stable: "Ask Joseph to", tentative: "run NixOS"}, 1000

      send_frames(channel, third)
      assert_receive {:live_pass, 3, _fields, _pid}, 1000
      assert_push "interim", %{seq: 3, stable: "Ask Joseph to run NixOS", tentative: "rebuild"}

      ref = push(channel, "stop", %{"last" => 15})
      assert_reply ref, :ok
      assert_push "final", %{text: "Ask Joseph to run nixos-rebuild switch."}, 2000
      refute_push "interim", _, 200
    end

    test "a pass still running at the stop is stopped, and its text never comes",
         %{socket: socket, device: device} do
      whisper_stub("the final text", fn _n -> {:hold, "too late"} end)
      {:ok, _reply, channel} = start(socket, device)

      frames = frames(tone(1))
      send_frames(channel, frames)
      assert_receive {:live_pass, 1, _fields, pass}, 1000
      ref = Process.monitor(pass)

      push(channel, "stop", %{"last" => length(frames) - 1})
      assert_push "final", %{text: "the final text"}, 2000
      # The live pass's caller was stopped, and with it the request.
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1000
      refute_push "interim", _, 200
      refute_receive {:live_pass, 2, _, _}
    end

    test "is skipped while the GPU is busy, and the final text still comes",
         %{socket: socket, device: device} do
      whisper_stub("the final text", fn _n -> "live" end)
      test = self()

      busy =
        Task.async(fn ->
          Joseph.Dictation.GPU.run(:check, fn ->
            send(test, {:busy, self()})

            receive do
              :go -> :ok
            end
          end)
        end)

      assert_receive {:busy, gpu_job}
      {:ok, _reply, channel} = start(socket, device)
      frames = frames(tone(1.5))
      send_frames(channel, frames)
      refute_push "interim", _, 300
      refute_received {:live_pass, _, _, _}

      send(gpu_job, :go)
      Task.await(busy)

      push(channel, "stop", %{"last" => length(frames) - 1})
      assert_push "final", %{text: "the final text"}, 2000
    end

    test "stops when the page says the user has stopped", %{socket: socket, device: device} do
      whisper_stub("done", fn _n -> "live" end)
      {:ok, _reply, channel} = start(socket, device)
      frames = frames(tone(2))

      send_frames(channel, Enum.take(frames, 5))
      assert_receive {:live_pass, 1, _fields, _pid}, 1000
      assert_push "interim", %{seq: 1}

      push(channel, "stopping", %{})
      send_frames(channel, Enum.drop(frames, 5))
      refute_receive {:live_pass, 2, _, _}, 300

      push(channel, "stop", %{"last" => length(frames) - 1})
      assert_push "final", %{text: "done"}, 2000
    end

    test "logs nothing of what the page sends, at any level", %{socket: socket, device: device} do
      # Phoenix logs each incoming message with its payload at debug level:
      # ten lines a second, each with the start of a frame of audio.
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      whisper_says("done")
      frames = frames(tone(0.5))

      log =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          {:ok, _reply, channel} = start(socket, device)
          send_frames(channel, frames)
          push(channel, "stopping", %{"why" => "release", "trace" => ["start@0"]})
          push(channel, "stop", %{"last" => length(frames) - 1})
          assert_push "final", %{text: "done"}, 2000
        end)

      # The join is still logged, with its token left out.
      assert log =~ "JOINED dictation:"
      refute log =~ "HANDLED"
      refute log =~ "binary"
      refute log =~ "Parameters: %{\"trace\""
    end

    test "logs why the page stopped, with event names and times only", %{
      socket: socket,
      device: device
    } do
      # Tests log warnings only; this one needs the info line.
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)

      whisper_stub("done", fn _n -> "live" end)
      {:ok, _reply, channel} = start(socket, device)
      frames = frames(tone(1))
      send_frames(channel, frames)

      log =
        ExUnit.CaptureLog.capture_log([level: :info], fn ->
          push(channel, "stopping", %{
            "why" => "release",
            "trace" => ["start@0", "pointercancel@3764", "said words here@5", "touchend@9000"]
          })

          push(channel, "stop", %{"last" => length(frames) - 1})
          assert_push "final", %{text: "done"}, 2000
        end)

      assert log =~ "Dictation stopped by the page: why=release audio=1.0s"
      assert log =~ "trace=start@0 pointercancel@3764 touchend@9000"
      refute log =~ "said words"

      # Anything that is not a short name is dropped.
      log =
        ExUnit.CaptureLog.capture_log([level: :info], fn ->
          {:ok, _reply, channel} = start(socket, device)
          send_frames(channel, frames)
          push(channel, "stopping", %{"why" => "Hello there", "trace" => "start@0"})
          push(channel, "stop", %{"last" => length(frames) - 1})
          assert_push "final", _, 2000
        end)

      assert log =~ ~r/why=\? audio=1\.0s trace=$/m
      refute log =~ "Hello"
    end

    test "silence asks the live engine nothing", %{socket: socket, device: device} do
      whisper_stub("", fn _n -> "never" end)
      {:ok, _reply, channel} = start(socket, device)
      send_frames(channel, frames(silence(1.5)))
      refute_receive {:live_pass, _, _, _}, 300
      refute_push "interim", _
    end
  end

  defp assert_closed do
    assert_receive {:socket_close, _pid, :normal}, 1000
  end
end
