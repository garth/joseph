defmodule Joseph.Dictation.TurnTest do
  use ExUnit.Case, async: false

  import Joseph.DictationHelpers

  alias Joseph.Dictation.Turn

  describe "mode/0" do
    test "is off without the model's address, whatever the setting says" do
      enable_dictation(turn: "on")
      assert Turn.mode() == "off"
      refute Turn.enabled?()
      refute Turn.acting?()
    end

    test "is shadow by default: verdicts are worked out and not acted on" do
      enable_dictation(turn_url: "http://voice.test")
      assert Turn.mode() == "shadow"
      assert Turn.enabled?()
      refute Turn.acting?()
    end

    test "acts when it is turned on, and anything unknown is off" do
      enable_dictation(turn_url: "http://voice.test", turn: "on")
      assert Turn.acting?()

      enable_dictation(turn_url: "http://voice.test", turn: "yes please")
      assert Turn.mode() == "off"
    end
  end

  describe "verdict/2" do
    setup do
      enable_dictation(turn_url: "http://voice.test")
    end

    test "is finished at 0.8 and unfinished at 0.3, and unsure between" do
      assert Turn.verdict(0.8, false) == :finished
      assert Turn.verdict(0.99, false) == :finished
      assert Turn.verdict(0.79, false) == :unsure
      assert Turn.verdict(0.31, false) == :unsure
      assert Turn.verdict(0.3, false) == :unfinished
      assert Turn.verdict(0.0, false) == :unfinished
    end

    test "is unsure with no answer from the model" do
      assert Turn.verdict(nil, false) == :unsure
    end

    test "is unfinished at a veto, however sure the model is" do
      assert Turn.verdict(0.99, true) == :unfinished
      assert Turn.verdict(nil, true) == :unfinished
    end

    test "waits 600 ms when finished, 3 s when unfinished, and the page's own when unsure" do
      assert Turn.wait_ms(:finished) == 600
      assert Turn.wait_ms(:unfinished) == 3000
      assert Turn.wait_ms(:unsure) == nil
    end

    test "takes its thresholds and waits from the settings" do
      enable_dictation(
        turn_url: "http://voice.test",
        turn_finished: 0.95,
        turn_unfinished: 0.1,
        turn_short_ms: 700,
        turn_long_ms: 2500
      )

      assert Turn.verdict(0.9, false) == :unsure
      assert Turn.verdict(0.2, false) == :unsure
      assert Turn.wait_ms(:finished) == 700
      assert Turn.wait_ms(:unfinished) == 2500
    end
  end

  describe "veto?/1" do
    test "is true for text that ends on a joining word or a filler" do
      for text <- [
            "send it to Anna and",
            "I want the",
            "ask Joseph because",
            "the weather in, um",
            "what about my",
            "Turn it off or",
            "wait UM."
          ] do
        assert Turn.veto?(text), text
      end
    end

    test "is true for text that trails off" do
      assert Turn.veto?("what is the weather in...")
      assert Turn.veto?("first the tests,")
      assert Turn.veto?("so then —")
    end

    test "is false for text that may be over, and for none" do
      for text <- [
            "",
            "   ",
            "what time is it",
            "What time is it?",
            "who is it for",
            "I think so",
            "turn it on",
            "Send it to Anna."
          ] do
        refute Turn.veto?(text), text
      end

      refute Turn.veto?(nil)
    end
  end

  describe "veto?/1 on a sentence that stops short" do
    @phrases Path.expand("../../support/fixtures/turn_phrases_unseen.txt", __DIR__)
    @external_resource @phrases

    test "is true where the last word wants another after it" do
      for text <- [
            "Remind me to buy",
            "Remind me to buy.",
            "Can you add",
            "Tell Joseph to",
            "Ask Joseph",
            "Send it to",
            "I need to pick up",
            "What's the weather in",
            "How do I get to",
            "Thanks. Now remind me to order"
          ] do
        assert Turn.veto?(text), text
      end
    end

    test "is false for a whole sentence that ends on the same words" do
      for text <- [
            "What did I ask you to buy?",
            "Who should I send it to?",
            "Which room is it in?",
            "What does it cost?",
            "Can you help?",
            "Turn the light on",
            "Log me in",
            "The one I was looking for",
            "Remind me what the time is"
          ] do
        refute Turn.veto?(text), text
      end
    end

    # Measured on 24 December 2026, when these phrases were new to the rule:
    # 83 of the 120 unfinished sentences held, and 4 of the 120 whole ones.
    # Before the rule, 28 of the unfinished ones were.
    test "holds most sentences that stop short, and few whole ones" do
      {unfinished, finished} =
        @phrases
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.reject(&String.starts_with?(&1, "#"))
        |> Enum.split_with(&String.contains?(&1, "|"))

      assert {length(unfinished), length(finished)} == {120, 120}
      said = Enum.map(unfinished, &(&1 |> String.split("|") |> hd()))
      assert Enum.count(said, &Turn.veto?/1) >= 80
      assert Enum.count(finished, &Turn.veto?/1) <= 6
    end
  end

  describe "probability/1" do
    setup do
      enable_dictation(turn_url: "http://voice.test/")
    end

    test "posts the audio to /turn and gives the model's probability" do
      test = self()

      Req.Test.stub(Joseph.Dictation.Engines, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:asked, conn.method, conn.host, conn.request_path, body})
        Req.Test.json(conn, %{"probability" => 0.93})
      end)

      assert Turn.probability(<<1, 2, 3, 4>>) == {:ok, 0.93}
      assert_received {:asked, "POST", "voice.test", "/turn", <<1, 2, 3, 4>>}
    end

    test "is an error when the service fails, is away or says something else" do
      Req.Test.stub(Joseph.Dictation.Engines, &Plug.Conn.send_resp(&1, 500, "no"))
      assert Turn.probability(<<0, 0>>) == {:error, :engine_failed}

      Req.Test.stub(Joseph.Dictation.Engines, &Req.Test.transport_error(&1, :econnrefused))
      assert Turn.probability(<<0, 0>>) == {:error, :engine_down}

      for body <- [%{"probability" => 1.5}, %{"probability" => "0.9"}, %{"other" => 1}] do
        Req.Test.stub(Joseph.Dictation.Engines, &Req.Test.json(&1, body))
        assert Turn.probability(<<0, 0>>) == {:error, :engine_failed}
      end
    end
  end
end
