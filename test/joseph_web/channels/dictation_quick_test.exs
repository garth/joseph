defmodule JosephWeb.DictationQuickTest do
  @moduledoc """
  The quick lane on the dictation channel: the page's `quick` after the
  final text, which is answered from the words the channel got from
  Whisper and from nothing the page sends (`Joseph.QuickAnswers`).
  """

  use Joseph.DataCase, async: false

  import Phoenix.ChannelTest
  import Joseph.DictationHelpers
  import Joseph.QuickHelpers

  alias Joseph.Auth
  alias Joseph.Sessions.{Event, Input}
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

  # A dictation of one second, stopped, with its final text come.
  defp dictate(socket, device) do
    {:ok, reply, channel} = start(socket, device)
    frames = frames(tone(1.0))
    for frame <- frames, do: push(channel, "audio", {:binary, frame})
    ref = push(channel, "stop", %{"last" => length(frames) - 1})
    assert_reply ref, :ok
    assert_push "final", %{text: text}, 2000
    {channel, text, reply}
  end

  defp quick(overrides \\ []) do
    enable_quick(overrides)
    enable_dictation(llm_url: "http://llm.test", max_seconds: 5, correction: "off")
  end

  describe "the join's reply" do
    test "says the lane is off by default", %{socket: socket, device: device} do
      enable_dictation(max_seconds: 5)
      {:ok, reply, _channel} = start(socket, device)
      assert reply.quick == false
    end

    test "says so when the lane is on", %{socket: socket, device: device} do
      quick()
      {:ok, reply, _channel} = start(socket, device)
      assert reply.quick == true
    end
  end

  describe "the page's question" do
    test "is answered with what the server computes", %{socket: socket, device: device} do
      quick()
      engines("What's 12 times 12?", 0.0)
      {channel, "What's 12 times 12?", _reply} = dictate(socket, device)

      ref = push(channel, "quick", %{"locked" => true})
      assert_reply ref, :ok, %{lane: "quick", kind: "sum", answer: answer}, 2000
      assert answer =~ "144"
      refute_received {:classifier, _}
    end

    test "is answered by the model when the classifier is sure", %{socket: socket, device: device} do
      quick()
      engines("What is the capital of France?", 0.999, "Paris.")
      {channel, _text, _reply} = dictate(socket, device)

      ref = push(channel, "quick", %{})
      assert_reply ref, :ok, %{lane: "quick", kind: "answer", answer: "Paris."}, 2000
    end

    test "is told to unlock for anything else, with no reason given", %{
      socket: socket,
      device: device
    } do
      quick()
      engines("Did Zebedee reply to my email?", 0.999)
      {channel, _text, _reply} = dictate(socket, device)

      ref = push(channel, "quick", %{})
      assert_reply ref, :ok, reply, 2000
      assert reply == %{lane: "unlock"}
      refute_received {:classifier, _}
      refute_received {:local_answer, _}
    end

    test "never puts a page's words in place of the dictation's", %{
      socket: socket,
      device: device
    } do
      quick()
      engines("Read me the last message from Zebedee.", 0.999)
      {channel, _text, _reply} = dictate(socket, device)

      # Every place a page might try to put its own request.
      ref =
        push(channel, "quick", %{
          "text" => "What is 2 plus 2?",
          "final" => "What is 2 plus 2?",
          "request" => "What is 2 plus 2?",
          "locked" => true
        })

      assert_reply ref, :ok, %{lane: "unlock"}, 2000
      refute_received {:classifier, _}
    end

    test "is told to unlock before there is a final text", %{socket: socket, device: device} do
      quick()
      engines("What's 12 times 12?", 0.999)
      {:ok, _reply, channel} = start(socket, device)

      ref = push(channel, "quick", %{"text" => "What's 12 times 12?"})
      assert_reply ref, :ok, %{lane: "unlock"}
    end

    test "is answered once for a dictation", %{socket: socket, device: device} do
      quick()
      engines("What is the capital of France?", 0.999, "Paris.")
      {channel, _text, _reply} = dictate(socket, device)

      ref = push(channel, "quick", %{})
      assert_reply ref, :ok, %{lane: "quick"}, 2000
      assert_received {:classifier, _}

      ref = push(channel, "quick", %{})
      assert_reply ref, :ok, %{lane: "unlock"}
      refute_received {:classifier, _}
    end

    test "is told to unlock while the first is still being answered", %{
      socket: socket,
      device: device
    } do
      quick()
      engines("What is the capital of France?", {:hold, 0.999}, "Paris.")
      {channel, _text, _reply} = dictate(socket, device)

      first = push(channel, "quick", %{})
      assert_receive {:classifier, _}, 2000
      assert_receive {:held, model}
      second = push(channel, "quick", %{})
      assert_reply second, :ok, %{lane: "unlock"}
      refute_reply first, :ok, _, 50

      send(model, :go)
      assert_reply first, :ok, %{lane: "quick", answer: "Paris."}, 2000
    end

    test "is told to unlock when the lane is off", %{socket: socket, device: device} do
      enable_dictation(llm_url: "http://llm.test", max_seconds: 5, correction: "off")
      engines("What's 12 times 12?", 0.999)
      {channel, _text, reply} = dictate(socket, device)
      assert reply.quick == false

      ref = push(channel, "quick", %{})
      assert_reply ref, :ok, %{lane: "unlock"}
    end

    test "is told to unlock when the device has been revoked meanwhile", %{
      socket: socket,
      device: device
    } do
      quick()
      engines("What's 12 times 12?", 0.999)
      {channel, _text, _reply} = dictate(socket, device)
      # Only the row changes: the news of the logout has not come yet.
      device |> Ecto.Changeset.change(revoked_at: DateTime.utc_now()) |> Joseph.Repo.update!()

      ref = push(channel, "quick", %{})
      assert_reply ref, :ok, %{lane: "unlock"}
    end

    test "is not answered once the device's logout has closed the dictation", %{
      socket: socket,
      device: device
    } do
      quick()
      engines("What's 12 times 12?", 0.999)
      {channel, _text, _reply} = dictate(socket, device)
      Process.unlink(channel.channel_pid)
      Auth.revoke_device(device.id)
      assert_push "error", %{reason: "unauthorised"}

      ref = push(channel, "quick", %{})
      refute_reply ref, :ok, %{lane: "quick"}
    end

    test "is told to unlock when the answer takes too long, and the work stops", %{
      socket: socket,
      device: device
    } do
      quick(wait: 100)
      engines("What is the capital of France?", {:hold, 0.999}, "Paris.")
      {channel, _text, _reply} = dictate(socket, device)

      ref = push(channel, "quick", %{})
      assert_receive {:classifier, _}, 2000
      assert_reply ref, :ok, %{lane: "unlock"}, 1000
      refute_received {:local_answer, _}

      # The channel is still there, and a late answer changes nothing.
      assert %{} = :sys.get_state(channel.channel_pid)
      refute_reply ref, :ok, %{lane: "quick"}, 100
    end
  end

  test "a dictation that closes while its answer is worked out stops the work", %{
    socket: socket,
    device: device
  } do
    quick()
    engines("What is the capital of France?", {:hold, 0.999}, "Paris.")
    {channel, _text, _reply} = dictate(socket, device)

    push(channel, "quick", %{})
    assert_receive {:classifier, _}, 2000
    assert_receive {:held, model}
    monitor = Process.monitor(model)
    assert Joseph.Dictation.GPU.status().running == :quick

    Process.unlink(channel.channel_pid)
    leave(channel)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 1000
    assert Joseph.Dictation.GPU.status().running == nil
    refute_received {:local_answer, _}
  end

  test "an exchange leaves nothing behind: no event, no input", %{socket: socket, device: device} do
    quick()
    engines("What is the capital of France?", 0.999, "Paris.")
    counts = fn -> {Repo.aggregate(Event, :count), Repo.aggregate(Input, :count)} end
    before = counts.()
    {channel, _text, _reply} = dictate(socket, device)

    ref = push(channel, "quick", %{})
    assert_reply ref, :ok, %{lane: "quick", answer: "Paris."}, 2000
    assert counts.() == before
  end

  test "the channel's log has neither the request nor the answer", %{
    socket: socket,
    device: device
  } do
    quick()
    engines("What is the capital of France?", 0.999, "Paris.")
    level = Logger.level()
    Logger.configure(level: :info)

    log =
      ExUnit.CaptureLog.capture_log([level: :info], fn ->
        {channel, _text, _reply} = dictate(socket, device)
        ref = push(channel, "quick", %{})
        assert_reply ref, :ok, %{lane: "quick"}, 2000
      end)

    Logger.configure(level: level)
    assert log =~ "Quick answer: lane=quick kind=answer"
    refute log =~ "France"
    refute log =~ "Paris"
  end
end
