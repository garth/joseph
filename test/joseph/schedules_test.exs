defmodule Joseph.SchedulesTest do
  # Deleting a schedule removes its row in the schedules table too.
  use Joseph.DataCase

  alias Joseph.Paths
  alias Joseph.Schedules

  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

  @good "---\nevery: 6h\n---\nDo the thing.\n"

  setup do
    Schedules.reload()

    on_exit(fn ->
      File.rm_rf!(Paths.get(:vault))
      Schedules.reload()
    end)

    :ok
  end

  defp path(id), do: Path.join([Paths.get(:vault), "schedules", id <> ".md"])

  test "write/2 puts the file in the vault and the schedule into use" do
    Schedules.subscribe()

    assert {:ok, %{id: "nightly", trigger: {:every, 21_600}}} = Schedules.write("nightly", @good)

    assert File.read!(path("nightly")) == @good
    assert [%{id: "nightly"}] = Schedules.list()
    assert %{prompt: "Do the thing."} = Schedules.get("nightly")
    assert_received {:schedules_changed, %{added: ["nightly"]}}
  end

  test "write/2 replaces a schedule" do
    {:ok, _schedule} = Schedules.write("nightly", @good)

    assert {:ok, %{trigger: {:every, 3600}}} =
             Schedules.write("nightly", "---\nevery: 1h\n---\nDo the thing.\n")

    assert %{trigger: {:every, 3600}} = Schedules.get("nightly")
    assert [_only] = Schedules.list()
  end

  test "write/2 writes nothing that is not a schedule" do
    {:ok, _schedule} = Schedules.write("nightly", @good)

    assert {:error, {:invalid_schedule, [problem]}} =
             Schedules.write("nightly", "---\nevery: whenever\n---\nDo the thing.\n")

    assert problem =~ "every must be a time"
    assert File.read!(path("nightly")) == @good

    assert {:error, {:invalid_schedule, [_]}} = Schedules.write("../escape", @good)
    assert {:error, {:invalid_schedule, [_]}} = Schedules.write("Nightly", @good)
  end

  test "delete/1 removes the file and the schedule" do
    {:ok, _schedule} = Schedules.write("nightly", @good)

    assert :ok = Schedules.delete("nightly")

    refute File.exists?(path("nightly"))
    assert Schedules.list() == []
    assert Schedules.delete("nightly") == {:error, :not_found}
    assert Schedules.delete("../escape") == {:error, :not_found}
  end

  test "a file put in the vault by hand is found" do
    File.mkdir_p!(Path.dirname(path("by-hand")))
    File.write!(path("by-hand"), @good)

    assert %{added: ["by-hand"]} = Schedules.reload()
    assert %{id: "by-hand"} = Schedules.get("by-hand")
    assert Schedules.problems() == %{}
  end
end
