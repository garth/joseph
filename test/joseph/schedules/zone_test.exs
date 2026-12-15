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
end
