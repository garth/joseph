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

  defp start(socket, device, params \\ %{}) do
    params = Map.merge(%{"token" => DictationChannel.token(device.id)}, params)
    subscribe_and_join(socket, DictationChannel, "dictation:#{Ecto.UUID.generate()}", params)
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
      terminal = JosephWeb.TerminalChannel.token(device.id)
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

    @tag :capture_log
    test "refuses Whisper's text when it looks like a broken GPU's, and asks for a restart",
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

      # A loop is refused as well, with no restart.
      File.rm!(file)
      :persistent_term.erase({Joseph.Dictation, :restarted, :whisper})
      whisper_says(String.duplicate("thank you ", 8))
      {:ok, _reply, channel} = start(socket, device)
      send_frames(channel, frames)
      push(channel, "stop", %{"last" => length(frames) - 1})
      assert_push "error", %{reason: "garbled"}, 2000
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

  defp assert_closed do
    assert_receive {:socket_close, _pid, :normal}, 1000
  end
end
