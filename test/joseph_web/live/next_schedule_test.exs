defmodule JosephWeb.NextScheduleTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Paths
  alias Joseph.Schedules
  alias Joseph.Schedules.Scheduler
  alias JosephWeb.NextScheduleComponent, as: Next

  import Joseph.VaultHelpers

  # The vault, and the schedules in it, are this test's own.
  setup :own_vault

  @now ~U[2027-03-12 17:00:00Z]

  defp later(seconds), do: DateTime.add(@now, seconds, :second)

  describe "countdown/2" do
    test "counts minutes, rounded up" do
      assert Next.countdown(later(35 * 60), @now) == "in 35 min"
      assert Next.countdown(later(34 * 60 + 10), @now) == "in 35 min"
      assert Next.countdown(later(20), @now) == "in 1 min"
      assert Next.countdown(later(59 * 60 + 1), @now) == "in 1 h"
    end

    test "counts hours and minutes under a day" do
      assert Next.countdown(later(2 * 3600 + 10 * 60), @now) == "in 2 h 10 min"
      assert Next.countdown(later(3600), @now) == "in 1 h"
      assert Next.countdown(later(23 * 3600 + 59 * 60), @now) == "in 23 h 59 min"
    end

    test "counts days from a day on, to the nearest day" do
      assert Next.countdown(later(24 * 3600), @now) == "in 1 day"
      assert Next.countdown(later(35 * 3600), @now) == "in 1 day"
      assert Next.countdown(later(36 * 3600), @now) == "in 2 days"
      assert Next.countdown(later(3 * 86_400), @now) == "in 3 days"
    end

    test "is now once it is due" do
      assert Next.countdown(@now, @now) == "now"
      assert Next.countdown(later(-90), @now) == "now"
    end
  end

  describe "spoken/2" do
    test "writes the words out for a screen reader" do
      assert Next.spoken(later(35 * 60), @now) == "in 35 minutes"
      assert Next.spoken(later(60), @now) == "in 1 minute"
      assert Next.spoken(later(2 * 3600 + 10 * 60), @now) == "in 2 hours 10 minutes"
      assert Next.spoken(later(3600 + 60), @now) == "in 1 hour 1 minute"
      assert Next.spoken(later(3 * 86_400), @now) == "in 3 days"
      assert Next.spoken(@now, @now) == "due now"
    end
  end

  test "local_time/2 shows the run in the device's zone, or in UTC" do
    assert Next.local_time(@now, "Europe/London") == "Fri 12 Mar 17:00 GMT"
    assert Next.local_time(@now, "America/Toronto") == "Fri 12 Mar 12:00 EST"
    assert Next.local_time(@now, nil) == "Fri 12 Mar 17:00 UTC"
  end

  describe "the header" do
    setup do
      Schedules.reload()

      on_exit(fn ->
        File.rm_rf!(Paths.get(:vault))
        Schedules.reload()
      end)

      :ok
    end

    defp write(id, front_matter) do
      {:ok, _schedule} = Schedules.write(id, "---\n#{front_matter}\n---\nDo the thing.\n")
      Scheduler.plan()
    end

    test "shows the next schedule's name and countdown beside the clock", %{conn: conn} do
      write("resume-pr91-review", "every: 35m")
      write("nightly", "every: 6h")

      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(
               view,
               "button#nav-schedules[aria-haspopup='dialog'] #nav-schedules-name",
               "resume-pr91-review"
             )

      assert has_element?(view, "#nav-schedules-countdown", "in 35 min")

      assert has_element?(
               view,
               "#nav-schedules[aria-label='Schedules: next, resume-pr91-review in 35 minutes']"
             )

      assert view |> element("#nav-schedules") |> render() =~ "Next: resume-pr91-review"
    end

    test "is on every page, not only the dashboard", %{conn: conn} do
      write("resume-pr91-review", "every: 35m")

      {:ok, view, _html} = live(conn, ~p"/schedules")
      assert has_element?(view, "#nav-schedules-name", "resume-pr91-review")
    end

    test "shows the icon alone when nothing is to come", %{conn: conn} do
      write("paused", "every: 35m\npaused: true")

      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(view, "button#nav-schedules[aria-expanded='false']")
      refute has_element?(view, "#nav-schedules-next")
      refute has_element?(view, "#nav-schedules[aria-label]")
    end

    test "follows a change to the schedules without a reload", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/schedules")
      refute has_element?(view, "#nav-schedules-next")

      write("resume-pr91-review", "every: 2h")

      # The page passes the message to its header with send_update/2, a
      # message of its own, so the first render may be from before it.
      render(view)
      assert has_element?(view, "#nav-schedules-countdown", "in 2 h")

      {:ok, _} = Schedules.set("resume-pr91-review", "paused", true)
      Scheduler.plan()

      render(view)
      refute has_element?(view, "#nav-schedules-next")
    end
  end
end
