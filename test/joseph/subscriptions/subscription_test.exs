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

  test "the actions that start work are not built yet" do
    text = "---\ntopic: a/b\naction: new-session\n---\nDo it.\n"
    assert {:error, [problem]} = Subscription.parse("x", text)
    assert problem =~ "action"
    assert problem =~ "notify"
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
