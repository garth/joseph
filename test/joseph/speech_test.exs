defmodule Joseph.SpeechTest do
  # Not async: the settings, the stub and the limits are the server's.
  use Joseph.DataCase, async: false

  import Joseph.SpeechHelpers
  import ExUnit.CaptureLog

  alias Joseph.{Preferences, Speech}
  alias Joseph.Speech.Limiter

  test "without a service there is no voice, and nothing is asked" do
    refute Speech.available?()
    assert Speech.voices() == []
    assert Speech.speak("Hello.", "phone") == {:error, :off}

    enable_speech(voices: [])
    refute Speech.available?()
  end

  test "the words go to the service in the body, with the voice's name" do
    enable_speech()
    speech_answers()
    assert Speech.speak("It's done; $(rm -rf /) & 'so' on.", "phone") == {:ok, wav()}
    assert_received {:spoken, "northern_english_male", "It's done; $(rm -rf /) & 'so' on."}
  end

  test "the voice is the user's choice while it is installed" do
    enable_speech()
    assert Speech.voice() == "northern_english_male"
    assert Speech.choose("alba") == {:ok, "alba"}
    assert Speech.voice() == "alba"
    assert Speech.choose("nobody") == {:error, :unknown}
    assert Speech.voice() == "alba"

    speech_answers()
    assert {:ok, _} = Speech.speak("Hello.", "phone")
    assert_received {:spoken, "alba", "Hello."}

    # Taken off the server since: the configured one reads, and the choice
    # stands for when it comes back.
    enable_speech(voices: ["northern_english_male"])
    assert Speech.voice() == "northern_english_male"
    assert Preferences.speech_voice() == "alba"

    enable_speech(voices: ["other"])
    assert Speech.voice() == "other"
  end

  test "a voice's name is written out for the settings" do
    assert Speech.label("northern_english_male") == "Northern English Male"
    assert Speech.label("alba") == "Alba"
  end

  test "nothing to read and too much of it are refused before the service is asked" do
    enable_speech()
    speech_answers()
    assert Speech.speak(" \n ", "phone") == {:error, :empty}
    assert Speech.speak(<<255, 254>>, "phone") == {:error, :empty}
    assert Speech.speak(String.duplicate("é", 1001), "phone") == {:error, :too_long}
    refute_received {:spoken, _, _}
    assert {:ok, _} = Speech.speak(String.duplicate("é", 1000), "phone")
  end

  test "words with nothing to say, such as a picture, are no failure" do
    enable_speech()
    Req.Test.stub(Joseph.Speech.Engine, &Plug.Conn.send_resp(&1, 400, "nothing_to_read"))

    log = capture_log(fn -> assert Speech.speak("🎉", "phone") == {:error, :empty} end)
    refute log =~ "Reading aloud"
  end

  test "a failure is an error, and the log has its kind and none of the words" do
    enable_speech()

    answers = [
      &Plug.Conn.send_resp(&1, 500, "the secret words"),
      &Plug.Conn.send_resp(&1, 200, "the secret words, which are no sound"),
      &Req.Test.transport_error(&1, :econnrefused),
      fn _conn -> raise "the secret words" end
    ]

    for answer <- answers do
      Req.Test.stub(Joseph.Speech.Engine, answer)

      log =
        capture_log(fn ->
          assert Speech.speak("Read the secret words.", "phone") == {:error, :failed}
        end)

      assert log =~ "Reading aloud: the speech service"
      refute log =~ "secret"
    end
  end

  test "words too long to say, and a service taken up with others, are told apart from a failure" do
    enable_speech()

    for {status, reason} <- [{413, :too_long}, {503, :busy}] do
      Req.Test.stub(Joseph.Speech.Engine, &Plug.Conn.send_resp(&1, status, "{}"))
      log = capture_log(fn -> assert Speech.speak("1, 2.", "phone") == {:error, reason} end)
      refute log =~ "Reading aloud"
    end
  end

  test "a redirect is not followed, so the words go to no other address" do
    enable_speech()
    test = self()

    Req.Test.stub(Joseph.Speech.Engine, fn conn ->
      send(test, {:asked, conn.host})

      conn
      |> Plug.Conn.put_resp_header("location", "http://elsewhere.test/speak")
      |> Plug.Conn.send_resp(307, "")
    end)

    capture_log(fn -> assert Speech.speak("Hello.", "phone") == {:error, :failed} end)
    assert_received {:asked, "speech.test"}
    refute_received {:asked, _}
  end

  test "an answer longer than any speech is dropped" do
    enable_speech()
    speech_answers(wav(div(Speech.most_bytes(), 2) - 22))
    assert {:ok, longest} = Speech.speak("Hello.", "phone")
    assert byte_size(longest) == Speech.most_bytes()

    speech_answers(wav(div(Speech.most_bytes(), 2) - 21))
    capture_log(fn -> assert Speech.speak("Hello.", "phone") == {:error, :failed} end)
  end

  test "an answer that goes on coming, a byte at a time, is given up at the time limit" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 100000\r\n\r\nRIFF")
         trickle(socket)
       end}
    )

    enable_speech(url: "http://127.0.0.1:#{port}", timeout: 500, req_options: [])

    capture_log(fn ->
      task = Task.async(fn -> Speech.speak("Hello.", "phone") end)
      assert Task.yield(task, 5_000) == {:ok, {:error, :failed}}
    end)
  end

  defp trickle(socket) do
    Process.sleep(50)
    if :gen_tcp.send(socket, "x") == :ok, do: trickle(socket)
  end

  describe "the limits" do
    setup do
      enable_speech()
      before = Application.get_env(:joseph, Limiter, [])
      on_exit(fn -> Application.put_env(:joseph, Limiter, before) end)
      :ok
    end

    defp limits(limits), do: Application.put_env(:joseph, Limiter, limits)

    # Holds a place until told to let go.
    defp hold(device) do
      test = self()

      pid =
        spawn(fn ->
          Limiter.run(device, 1, fn ->
            send(test, {:held, self()})

            receive do
              :go -> :ok
            end
          end)

          send(test, {:gone, self()})
        end)

      assert_receive {:held, ^pid}
      pid
    end

    test "two pieces at one time for a device, and four for the server" do
      phone = hold("phone")
      hold("phone")
      assert Limiter.run("phone", 1, fn -> :ran end) == {:error, :busy}
      assert Limiter.run("laptop", 1, fn -> :ran end) == :ran
      hold("laptop")
      hold("tablet")
      assert Limiter.run("desktop", 1, fn -> :ran end) == {:error, :busy}

      send(phone, :go)
      assert_receive {:gone, ^phone}
      assert Limiter.run("desktop", 1, fn -> :ran end) == :ran
    end

    test "a place comes back when the process that took it dies, or raises" do
      limits(at_once: 1)
      pid = hold("phone")
      assert Limiter.run("phone", 1, fn -> :ran end) == {:error, :busy}
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
      :sys.get_state(Limiter)
      assert_raise RuntimeError, fn -> Limiter.run("phone", 1, fn -> raise "no" end) end
      assert Limiter.run("phone", 1, fn -> :ran end) == :ran
    end

    test "so many pieces and characters a minute for each device" do
      limits(requests: 2)
      assert Limiter.run("phone", 1, fn -> :ran end) == :ran
      assert Limiter.run("phone", 1, fn -> :ran end) == :ran
      assert Limiter.run("phone", 1, fn -> :ran end) == {:error, :busy}
      assert Limiter.run("laptop", 1, fn -> :ran end) == :ran

      Limiter.reset()
      limits(chars: 10)
      assert Limiter.run("phone", 8, fn -> :ran end) == :ran
      assert Limiter.run("phone", 3, fn -> :ran end) == {:error, :busy}
      assert Limiter.run("phone", 2, fn -> :ran end) == :ran

      # The window passes.
      limits(chars: 10, window_ms: 0)
      Process.sleep(2)
      assert Limiter.run("phone", 10, fn -> :ran end) == :ran
    end
  end
end
