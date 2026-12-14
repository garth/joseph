defmodule Joseph.Schedules.NextTest do
  use Joseph.DataCase

  alias Joseph.Paths
  alias Joseph.Schedules
  alias Joseph.Schedules.Scheduler

  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

  setup do
    Schedules.reload()

    on_exit(fn ->
      File.rm_rf!(Paths.get(:vault))
      Schedules.reload()
    end)

    :ok
  end

  @now ~U[2027-03-12 17:00:00.000000Z]

  defp write(id, front_matter) do
    {:ok, schedule} = Schedules.write(id, "---\n#{front_matter}\n---\nDo the thing.\n")
    schedule
  end

  test "is nil when there are no schedules" do
    assert Schedules.next(@now) == nil
  end

  test "is the schedule that fires first" do
    write("later", "every: 2h")
    write("sooner", "every: 30m")
    write("nightly", ~s(when: "0 21 * * *"\ntz: UTC))
    Scheduler.plan(@now)

    assert %{schedule: %{id: "sooner"}, next_run_at: at} = Schedules.next(@now)
    assert DateTime.compare(at, ~U[2027-03-12 17:30:00Z]) == :eq
  end

  test "leaves out paused schedules" do
    write("sooner", "every: 30m\npaused: true")
    write("later", "every: 2h")
    Scheduler.plan(@now)

    assert %{schedule: %{id: "later"}} = Schedules.next(@now)
  end

  test "is nil when every schedule is paused or has fired for the last time" do
    write("paused", "every: 30m\npaused: true")
    write("once", ~s(at: "2027-03-01T09:00:00Z"))
    Scheduler.plan(@now)

    assert Schedules.next(@now) == nil
  end

  test "goes by ID when two fire at the same instant" do
    write("b-second", "every: 1h")
    write("a-first", "every: 1h")
    Scheduler.plan(@now)

    assert %{schedule: %{id: "a-first"}} = Schedules.next(@now)
  end

  test "the scheduler says when it plans a schedule" do
    Schedules.subscribe_runs()
    write("hourly", "every: 1h")
    Scheduler.plan(@now)

    assert_received :schedule_runs_changed
  end

  test "the store says when a schedule is removed" do
    write("hourly", "every: 1h")
    Schedules.subscribe_runs()
    :ok = Schedules.delete("hourly")

    assert_received :schedule_runs_changed
  end
end
