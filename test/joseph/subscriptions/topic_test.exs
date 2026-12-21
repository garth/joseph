defmodule Joseph.Subscriptions.TopicTest do
  use ExUnit.Case, async: true

  alias Joseph.Subscriptions.Topic

  test "matches topics against filters as MQTT defines them" do
    for {filter, topic, expected} <- [
          {"home/storage/alerts/ups", "home/storage/alerts/ups", true},
          {"home/storage/alerts/ups", "home/storage/alerts/zfs", false},
          {"home/storage/alerts/ups", "home/storage/alerts/ups/x", false},
          {"home/+/alerts/ups", "home/storage/alerts/ups", true},
          {"home/+/alerts/ups", "home/storage/x/alerts/ups", false},
          {"home/#", "home", true},
          {"home/#", "home/storage/alerts/ups", true},
          {"home/storage/+", "home/storage", false},
          {"home/storage/+", "home/storage/", true},
          {"+/storage", "/storage", true},
          {"#", "$SYS/broker/uptime", false},
          {"+/broker/uptime", "$SYS/broker/uptime", false},
          {"$SYS/#", "$SYS/broker/uptime", true}
        ] do
      assert Topic.match?(filter, topic) == expected,
             "#{filter} against #{topic} should be #{expected}"
    end
  end

  test "checks that a filter is one a subscription may use" do
    assert Topic.valid_filter?("home/storage/alerts/ups")
    assert Topic.valid_filter?("home/+/alerts/#")

    for bad <- ["", "#", "home/#/ups", "home/st+/ups", "home/#x", "$SYS/broker", "a\0b", 7] do
      refute Topic.valid_filter?(bad), "#{inspect(bad)} should be refused"
    end
  end

  test "says whether every topic a filter matches is within an allowed filter" do
    allowed = ["home/storage/alerts/ups", "openScaleSync/pixel/+/measurements/#"]

    assert Topic.within?("home/storage/alerts/ups", allowed)
    assert Topic.within?("openScaleSync/pixel/1/measurements/insert", allowed)
    assert Topic.within?("openScaleSync/pixel/+/measurements/insert", allowed)
    assert Topic.within?("openScaleSync/pixel/+/measurements/#", allowed)

    refute Topic.within?("home/storage/alerts/+", allowed)
    refute Topic.within?("home/storage/#", allowed)
    refute Topic.within?("openScaleSync/pixel/#", allowed)
    refute Topic.within?("openScaleSync/+/1/measurements/insert", allowed)
    refute Topic.within?("home/storage/alerts/ups", [])
  end
end
