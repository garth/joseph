defmodule Joseph.Schedules.ZoneTest do
  use ExUnit.Case, async: true

  alias Joseph.Schedules.Zone

  describe "names/0" do
    test "lists the zones and links the database takes, and only those" do
      names = Zone.names()

      assert length(names) > 400
      assert names == Enum.sort(names)
      assert Enum.all?(names, &Zone.valid?/1)

      for name <- ["Europe/London", "America/Argentina/Buenos_Aires", "Etc/UTC", "US/Eastern"] do
        assert name in names
      end

      refute "Mars/Olympus" in names
    end
  end

  test "choices/1 gives each zone its offset at that instant" do
    winter = Zone.choices(~U[2026-01-15 12:00:00Z]) |> Map.new()
    summer = Zone.choices(~U[2026-07-15 12:00:00Z]) |> Map.new()

    assert map_size(winter) == length(Zone.names())
    assert winter["America/Toronto"] == "UTC-05:00"
    assert summer["America/Toronto"] == "UTC-04:00"
    assert winter["Asia/Kolkata"] == "UTC+05:30"
    assert winter["Etc/UTC"] == "UTC+00:00"
  end

  describe "search_key/1 and matches?/2" do
    test "fold case, and take underscores and spaces as one" do
      assert Zone.search_key("America/New_York") == "america/new york"
      assert Zone.search_key("  New   York ") == "new york"
      assert Zone.search_key("new_york") == "new york"
    end

    test "match anywhere in the name" do
      for query <- ["york", "New York", "new_york", "NEW YORK", "america/new", "w y"] do
        assert Zone.matches?("America/New_York", query), query
      end

      assert Zone.matches?("America/Toronto", "toronto")
      assert Zone.matches?("America/Argentina/Buenos_Aires", "buenos aires")
      refute Zone.matches?("America/Toronto", "york")
      refute Zone.matches?("America/New_York", "newyork")
    end
  end
end
