defmodule JosephWeb.DictationTurnTest do
  @moduledoc """
  The end of speech on the dictation channel: the page's `quiet`, the turn
  model's verdict and what is logged of it (`Joseph.Dictation.Turn`).
  """

  use Joseph.DataCase, async: false

  import Phoenix.ChannelTest
  import Joseph.DictationHelpers

  alias Joseph.Auth
  alias JosephWeb.{DictationChannel, UserSocket}

  @endpoint JosephWeb.Endpoint

  setup do
    "/login/link/" <> link = URI.parse(Auth.create_login_link().url).path
    {:ok, device, _token} = Auth.redeem_login_link(link, "Test browser")
    {:ok, socket} = connect(UserSocket, %{})
    %{device: device, socket: socket}
  end

  defp start(socket, device) do
    params = %{"token" => DictationChannel.token(device.id)}
    subscribe_and_join(socket, DictationChannel, "dictation:#{Ecto.UUID.generate()}", params)
  end

  # The turn model says `answer`: a probability, or a function of the
  # request's number, from 1, that gives one or `{:hold, probability}` to
  # wait for `:go` first, or `:fail`. The test is sent `{:turn, n, bytes}`.
  defp turn_says(answer) do
    test = self()
    asked = :counters.new(1, [])

    Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
      "/turn" = conn.request_path
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)
      :counters.add(asked, 1, 1)
      n = :counters.get(asked, 1)
      send(test, {:turn, n, body, self()})

      case if(is_function(answer), do: answer.(n), else: answer) do
        :fail ->
          Plug.Conn.send_resp(conn, 500, "")

        {:hold, probability} ->
          receive do
            :go -> Req.Test.json(conn, %{"probability" => probability})
          end

        probability ->
          Req.Test.json(conn, %{"probability" => probability})
      end
    end)
  end

  defp send_audio(channel, pcm) do
    for frame <- frames(pcm), do: push(channel, "audio", {:binary, frame})
  end

  defp info_log(fun) do
    level = Logger.level()
    Logger.configure(level: :info)

    try do
      ExUnit.CaptureLog.capture_log([level: :info], fun)
    after
      Logger.configure(level: level)
    end
  end

  # Waits until the channel has handled everything sent to it so far.
  defp settled(channel), do: :sys.get_state(channel.channel_pid)

  describe "when the server acts on verdicts" do
    setup do
      enable_dictation(max_seconds: 20, turn_url: "http://voice.test", turn: "on")
    end

    test "the join says that the page may ask", %{socket: socket, device: device} do
      assert {:ok, %{turn: true}, _channel} = start(socket, device)
    end

    test "a quiet is answered with the verdict and the wait", %{socket: socket, device: device} do
      turn_says(0.93)
      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(1))

      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      assert_push "turn", %{seq: 1, verdict: "finished", wait: 600}
    end

    test "an unfinished sentence waits longer, and a doubtful one as the page does",
         %{socket: socket, device: device} do
      turn_says(fn
        1 -> 0.1
        2 -> 0.5
      end)

      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(1))

      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      assert_push "turn", %{seq: 1, verdict: "unfinished", wait: 3000}

      push(channel, "quiet", %{"seq" => 2, "ms" => 300})
      assert_push "turn", %{seq: 2, verdict: "unsure", wait: nil}
    end

    test "the model hears the last eight seconds before the quiet, and no more",
         %{socket: socket, device: device} do
      turn_says(0.9)
      {:ok, _reply, channel} = start(socket, device)

      # Nine seconds: a second of silence, eight of tone, 300 ms of quiet.
      send_audio(channel, silence(0.7) <> tone(8) <> silence(0.3))
      push(channel, "quiet", %{"seq" => 1, "ms" => 300})

      assert_receive {:turn, 1, heard, _pid}, 1000
      assert byte_size(heard) == 8 * 32_000
      # All but 60 ms of the quiet is left off, so the audio ends with the tone.
      quiet = 60 * 32
      assert binary_part(heard, byte_size(heard) - quiet, quiet) == silence(0.06)
      refute binary_part(heard, byte_size(heard) - quiet - 320, 320) == silence(0.01)
    end

    test "a short dictation is sent whole", %{socket: socket, device: device} do
      turn_says(0.9)
      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(1))
      push(channel, "quiet", %{"seq" => 1})

      assert_receive {:turn, 1, heard, _pid}, 1000
      assert heard == tone(1)
    end

    test "the page's count of the quiet cannot take the speech away",
         %{socket: socket, device: device} do
      turn_says(0.9)
      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(2))

      # At most a second is taken off, whatever the page says.
      push(channel, "quiet", %{"seq" => 1, "ms" => 999_999})
      assert_receive {:turn, 1, heard, _pid}, 1000
      assert byte_size(heard) == 2 * 32_000 - 940 * 32

      push(channel, "quiet", %{"seq" => 2, "ms" => -5})
      assert_receive {:turn, 2, heard, _pid}, 1000
      assert byte_size(heard) == 2 * 32_000

      push(channel, "quiet", %{"seq" => 3, "ms" => "300"})
      assert_receive {:turn, 3, heard, _pid}, 1000
      assert byte_size(heard) == 2 * 32_000
    end

    test "live text that ends on a joining word vetoes an end, and only lengthens the wait",
         %{socket: socket, device: device} do
      turn_says(0.99)
      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(1))

      live = fn text ->
        :sys.replace_state(channel.channel_pid, fn socket ->
          Phoenix.Socket.assign(socket, :interim_text, text)
        end)
      end

      live.(%{stable: "send it to Anna", tentative: "and"})
      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      assert_push "turn", %{seq: 1, verdict: "unfinished", wait: 3000}

      # Text that reads as over brings no end nearer than the model's.
      live.(%{stable: "Send it to Anna.", tentative: ""})
      turn_says(0.5)
      push(channel, "quiet", %{"seq" => 2, "ms" => 300})
      assert_push "turn", %{seq: 2, verdict: "unsure", wait: nil}

      turn_says(0.1)
      push(channel, "quiet", %{"seq" => 3, "ms" => 300})
      assert_push "turn", %{seq: 3, verdict: "unfinished", wait: 3000}
    end

    test "a model that fails gives the page's own wait", %{socket: socket, device: device} do
      turn_says(:fail)
      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(1))

      push(channel, "quiet", %{"seq" => 4, "ms" => 300})
      assert_push "turn", %{seq: 4, verdict: "unsure", wait: nil}
    end

    test "a newer quiet replaces one the model has not answered",
         %{socket: socket, device: device} do
      turn_says(fn
        1 -> {:hold, 0.9}
        2 -> 0.2
      end)

      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(1))

      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      assert_receive {:turn, 1, _heard, _pid}, 1000
      push(channel, "quiet", %{"seq" => 2, "ms" => 300})

      assert_push "turn", %{seq: 2, verdict: "unfinished"}
      refute_push "turn", %{seq: 1}
    end

    test "speech that begins again drops the question", %{socket: socket, device: device} do
      turn_says({:hold, 0.9})
      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(1))

      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      assert_receive {:turn, 1, _heard, pid}, 1000
      push(channel, "speech", %{})
      settled(channel)
      send(pid, :go)

      refute_push "turn", _
    end

    test "a quiet with nothing heard, a bad one, or one after the stop asks nothing",
         %{socket: socket, device: device} do
      turn_says(0.9)
      {:ok, _reply, channel} = start(socket, device)

      push(channel, "quiet", %{"seq" => 1})
      push(channel, "quiet", %{"seq" => "1"})
      push(channel, "quiet", %{})
      send_audio(channel, tone(1))
      push(channel, "quiet", %{"seq" => -1})
      push(channel, "stopping", %{"why" => "pause"})
      push(channel, "quiet", %{"seq" => 2})
      settled(channel)

      refute_receive {:turn, _, _, _}, 100
      refute_push "turn", _
    end

    test "the page cannot ask more often than twice a second of the longest dictation",
         %{socket: socket, device: device} do
      enable_dictation(max_seconds: 2, turn_url: "http://voice.test", turn: "on")
      turn_says(0.9)
      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(1))

      for seq <- 1..4 do
        push(channel, "quiet", %{"seq" => seq})
        assert_push "turn", %{seq: ^seq}
      end

      push(channel, "quiet", %{"seq" => 5})
      settled(channel)
      refute_receive {:turn, 5, _, _}, 100
    end
  end

  describe "with live text" do
    setup do
      enable_dictation(
        max_seconds: 20,
        turn_url: "http://voice.test",
        turn: "on",
        interim_url: "http://whisper-live.test",
        interim_every: 1000
      )
    end

    # A second of speech brings the first live pass, and half a second more
    # is too little for another. The turn model is sure the user has
    # finished, as it is of "remind me to buy".
    defp speak(socket, device, live) do
      whisper_stub("The final text.", live, 0.99)
      {:ok, _reply, channel} = start(socket, device)
      [first, rest] = [tone(1), tone(0.5)]
      for frame <- frames(first), do: push(channel, "audio", {:binary, frame})
      assert_receive {:live_pass, 1, _fields, pid}, 1000
      for frame <- frames(rest, 10), do: push(channel, "audio", {:binary, frame})
      {channel, pid}
    end

    test "a sentence that stops short is held, with its last words heard by a pass of their own",
         %{socket: socket, device: device} do
      {channel, _pid} =
        speak(socket, device, fn
          1 -> "Right then"
          _ -> "Right then remind me to buy"
        end)

      assert_push "interim", %{tentative: "Right then"}, 1000
      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      assert_push "turn", %{seq: 1, verdict: "unfinished", wait: 3000}, 1000
    end

    test "a pass that began before the last words were said is followed by another",
         %{socket: socket, device: device} do
      {channel, pid} =
        speak(socket, device, fn
          1 -> {:hold, "Right then"}
          _ -> "Right then remind me to buy"
        end)

      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      settled(channel)
      refute_push "turn", _, 50
      send(pid, :go)
      assert_push "turn", %{seq: 1, verdict: "unfinished", wait: 3000}, 1000
    end

    test "a whole sentence is given the model's verdict", %{socket: socket, device: device} do
      {channel, _pid} =
        speak(socket, device, fn
          1 -> "Remind me to"
          _ -> "Remind me to buy milk"
        end)

      assert_push "interim", %{tentative: "Remind me to"}, 1000
      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      assert_push "turn", %{seq: 1, verdict: "finished", wait: 600}, 1000
    end

    test "text that is slow is waited for no longer than 800 ms",
         %{socket: socket, device: device} do
      {channel, _pid} =
        speak(socket, device, fn
          1 -> "Right then"
          _ -> {:hold, "Right then remind me to buy"}
        end)

      assert_push "interim", %{tentative: "Right then"}, 1000
      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      assert_receive {:live_pass, 2, _fields, pid}, 1000
      refute_push "turn", _, 500
      assert_push "turn", %{seq: 1, verdict: "finished"}, 1000
      # A pass left waiting would keep the queue from the tests after this one.
      send(pid, :go)
    end

    test "a graphics card that is busy is not waited for", %{socket: socket, device: device} do
      {channel, _pid} = speak(socket, device, fn _ -> "Right then" end)
      assert_push "interim", %{tentative: "Right then"}, 1000

      test = self()

      busy =
        Task.async(fn ->
          Joseph.Dictation.GPU.run(
            :final,
            fn ->
              send(test, :busy)

              receive do
                :go -> :ok
              after
                5000 -> :ok
              end
            end,
            10_000
          )
        end)

      assert_receive :busy, 1000
      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      assert_push "turn", %{seq: 1, verdict: "finished"}, 500
      Task.shutdown(busy, :brutal_kill)
      Joseph.Dictation.GPU.status()
    end

    test "speech that begins again while the text is waited for drops the verdict",
         %{socket: socket, device: device} do
      {channel, _pid} =
        speak(socket, device, fn
          1 -> "Right then"
          _ -> {:hold, "Right then remind me to buy"}
        end)

      assert_push "interim", %{tentative: "Right then"}, 1000
      push(channel, "quiet", %{"seq" => 1, "ms" => 300})
      assert_receive {:live_pass, 2, _fields, pid}, 1000
      push(channel, "speech", %{})
      settled(channel)
      send(pid, :go)
      refute_push "turn", _, 1000
    end
  end

  describe "in shadow mode" do
    setup do
      enable_dictation(max_seconds: 20, turn_url: "http://voice.test")
    end

    test "the verdict is worked out and logged, and the page is told nothing",
         %{socket: socket, device: device} do
      turn_says(0.93)
      assert {:ok, %{turn: true}, channel} = start(socket, device)
      send_audio(channel, tone(1.5))

      log =
        info_log(fn ->
          push(channel, "quiet", %{"seq" => 1, "ms" => 300})
          assert_receive {:turn, 1, _heard, _pid}, 1000
          settled(channel)
          Process.sleep(20)
          settled(channel)
          push(channel, "speech", %{})
          settled(channel)
        end)

      refute_push "turn", _

      assert log =~
               ~r/dictation turn: mode=shadow verdict=finished p=0\.93 veto=false model_ms=\d+ at_ms=1500 outcome=resumed after_ms=\d+/
    end

    test "a verdict that the dictation's end follows is logged with what ended it",
         %{socket: socket, device: device} do
      turn_says(0.2)
      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(1))

      log =
        info_log(fn ->
          push(channel, "quiet", %{"seq" => 1, "ms" => 300})
          assert_receive {:turn, 1, _heard, _pid}, 1000
          Process.sleep(20)
          push(channel, "stopping", %{"why" => "pause", "trace" => []})
          settled(channel)
        end)

      assert log =~ "verdict=unfinished p=0.20 veto=false"
      assert log =~ "outcome=ended why=pause"
    end

    test "nothing that was said is logged", %{socket: socket, device: device} do
      turn_says(0.9)
      {:ok, _reply, channel} = start(socket, device)
      send_audio(channel, tone(1))

      :sys.replace_state(channel.channel_pid, fn socket ->
        Phoenix.Socket.assign(socket, :interim_text, %{
          stable: "the door code is 4711",
          tentative: "and"
        })
      end)

      log =
        info_log(fn ->
          push(channel, "quiet", %{"seq" => 1, "ms" => 300})
          assert_receive {:turn, 1, _heard, _pid}, 1000
          Process.sleep(20)
          push(channel, "speech", %{})
          settled(channel)
        end)

      assert log =~ "verdict=unfinished p=0.90 veto=true"
      refute log =~ "4711"
      refute log =~ "door"
    end
  end

  describe "without the turn model" do
    setup do
      enable_dictation(max_seconds: 20)
    end

    test "the join says so, and a quiet asks nothing", %{socket: socket, device: device} do
      turn_says(0.9)
      assert {:ok, %{turn: false}, channel} = start(socket, device)
      send_audio(channel, tone(1))

      push(channel, "quiet", %{"seq" => 1})
      push(channel, "speech", %{})
      settled(channel)

      refute_receive {:turn, _, _, _}, 100
      refute_push "turn", _
    end
  end
end
