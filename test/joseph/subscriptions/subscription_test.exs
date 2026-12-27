defmodule Joseph.Subscriptions.SubscriptionTest do
  use ExUnit.Case, async: true

  alias Joseph.Subscriptions.Subscription

  @ups """
  ---
  topic: home/storage/alerts/ups
  action: notify
  format: nut
  ---
  Tell me when the UPS changes state.
  """

  test "reads a notify subscription with its defaults" do
    assert {:ok, sub} = Subscription.parse("ups", @ups)
    assert sub.id == "ups"
    assert sub.topics == ["home/storage/alerts/ups"]
    assert sub.action == "notify"
    assert sub.format == "nut"
    assert sub.rate == 12
    assert sub.paused == false
    assert sub.text == "Tell me when the UPS changes state."
    assert is_binary(sub.version)
  end

  test "takes a list of filters, a rate and paused" do
    text = """
    ---
    topic: [home/storage/alerts/ups, "home/+/alerts/ups"]
    action: notify
    format: nut
    rate: 4/h
    paused: true
    ---
    """

    assert {:ok, sub} = Subscription.parse("ups", text)
    assert sub.topics == ["home/storage/alerts/ups", "home/+/alerts/ups"]
    assert sub.rate == 4
    assert sub.paused
    assert sub.text == ""
  end

  test "the action that wakes a session is not built yet" do
    text = "---\ntopic: a/b\naction: send-to-session\n---\nDo it.\n"
    assert {:error, [problem]} = Subscription.parse("x", text)
    assert problem =~ "action"
    assert problem =~ "not built"
  end

  describe "action: new-session" do
    test "takes the task's settings as a schedule does, and a settle time" do
      text = """
      ---
      topic: example/scale/+/reading
      action: new-session
      settle: 20s
      rate: 6/h
      workspace: { type: repo, repo: training, lane: direct }
      harness: fake
      model: small
      effort: low
      report: silent-unless-attention
      ---
      Import the new readings.
      """

      assert {:ok, sub} = Subscription.parse("scale", text)
      assert sub.action == "new-session"
      assert sub.settle == 20
      assert sub.rate == 6
      assert sub.workspace == %{type: "repo", repo: "training", lane: "direct"}
      assert {sub.harness, sub.model, sub.effort} == {"fake", "small", "low"}
      assert sub.report == "silent-unless-attention"
      assert sub.text == "Import the new readings."
    end

    test "needs only a topic and the brief, and then starts at once and reports a digest" do
      assert {:ok, sub} =
               Subscription.parse("x", "---\ntopic: a/b\naction: new-session\n---\nGo.")

      assert {sub.settle, sub.report, sub.workspace, sub.format} == {0, "digest", nil, nil}
    end

    test "is refused without a brief, with a format, or with a setting that is wrong" do
      assert {:error, [problem]} =
               Subscription.parse("x", "---\ntopic: a/b\naction: new-session\n---\n")

      assert problem =~ "brief"

      for {line, word} <- [
            {"format: nut", "format"},
            {"settle: 3m", "settle"},
            {"settle: soon", "settle"},
            {"report: loud", "report"},
            {"workspace: { type: repo }", "workspace.repo"},
            {"overlap: queue", "overlap"}
          ] do
        text = "---\ntopic: a/b\naction: new-session\n#{line}\n---\nGo.\n"
        assert {:error, [problem]} = Subscription.parse("x", text)
        assert problem =~ word
      end
    end

    test "its settings are refused for a subscription that notifies" do
      text = "---\ntopic: a/b\naction: notify\nformat: nut\nsettle: 5s\nreport: digest\n---\n"
      assert {:error, problems} = Subscription.parse("x", text)

      assert Enum.sort(problems) == [
               "report only goes with action: new-session",
               "settle only goes with action: new-session"
             ]
    end
  end

  test "lists every problem, each naming its key" do
    text = """
    ---
    topic: "#"
    action: notify
    format: csv
    rate: lots
    retained: ignore
    paused: sometimes
    when: "0 7 * * *"
    ---
    """

    assert {:error, problems} = Subscription.parse("ups", text)
    assert length(problems) == 6
    text = Enum.join(problems, "\n")

    for key <- ~w(topic format rate retained paused when) do
      assert text =~ key
    end
  end

  test "needs a topic and a format, and an id that matches the name" do
    assert {:error, problems} = Subscription.parse("ups", "---\naction: notify\nid: other\n---\n")
    text = Enum.join(problems, "\n")
    assert text =~ "topic"
    assert text =~ "format"
    assert text =~ "id"

    assert {:error, _} = Subscription.parse("Bad Name", @ups)
    assert {:error, _} = Subscription.parse("ups", "no front matter")
    assert {:error, _} = Subscription.parse("ups", "---\ntopic: [a/b, \"$SYS/x\"]\n---\n")
    assert {:error, _} = Subscription.parse("ups", "---\ntopic: []\naction: notify\n---\n")
  end

  test "a key that is not a word is a problem, not a crash" do
    text =
      "---\ntopic: home/storage/alerts/ups\naction: notify\nformat: nut\n? [a, {b: c}]\n: 1\n---\n"

    assert {:error, [problem]} = Subscription.parse("ups", text)
    assert problem =~ "every key must be a word"
  end
end
