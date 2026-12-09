defmodule Joseph.Schedules.TimingTest do
  # None of this may depend on the machine's own zone. The suite is run
  # with TZ set to other zones to show that it does not, and "the
  # machine's zone" below keeps watch from inside.
  use ExUnit.Case, async: true

  alias Joseph.Schedules.{Cron, Schedule, Timing, Zone}

  defp schedule(front_matter) do
    {:ok, schedule} = Schedule.parse("test", "---\n#{front_matter}\n---\nDo it.\n")
    schedule
  end

  defp utc(text) do
    {:ok, at, 0} = DateTime.from_iso8601(text)
    at
  end

  # The next `count` firings after `from`, as the clock shows them in `zone`.
  defp firings(schedule, from, count, zone) do
    {firings, _} =
      Enum.map_reduce(1..count, from, fn _, last ->
        next = Timing.next(schedule, last)
        {next, next}
      end)

    Enum.map(firings, fn at ->
      at |> Zone.local(zone) |> Calendar.strftime("%Y-%m-%d %H:%M %Z")
    end)
  end

  describe "a cron expression" do
    test "is read in the schedule's zone and answered in UTC" do
      toronto = schedule(~s(when: "0 21 * * *"\ntz: America/Toronto))
      # 21:00 EST is 02:00 UTC the next day.
      assert Timing.next(toronto, utc("2026-12-09T12:00:00Z")) == utc("2026-12-10T02:00:00Z")

      london = schedule(~s(when: "0 21 * * *"\ntz: Europe/London))
      assert Timing.next(london, utc("2026-12-09T12:00:00Z")) == utc("2026-12-09T21:00:00Z")

      # With no tz a schedule is in UTC, as it always was.
      plain = schedule(~s(when: "0 21 * * *"))
      assert plain.tz == "Etc/UTC"
      assert Timing.next(plain, utc("2026-12-09T12:00:00Z")) == utc("2026-12-09T21:00:00Z")
    end

    test "fires strictly after the instant given" do
      daily = schedule(~s(when: "0 21 * * *"\ntz: Europe/London))
      assert Timing.next(daily, utc("2026-12-09T20:59:59Z")) == utc("2026-12-09T21:00:00Z")
      assert Timing.next(daily, utc("2026-12-09T21:00:00Z")) == utc("2026-12-10T21:00:00Z")
    end

    test "keeps to days of the week, as the schedule's zone has them" do
      weekdays = schedule(~s(when: "30 7 * * MON-FRI"\ntz: Pacific/Auckland))

      # Friday 11 December, 07:30 in Auckland, is still Thursday in UTC.
      assert firings(weekdays, utc("2026-12-10T00:00:00Z"), 3, "Pacific/Auckland") == [
               "2026-12-11 07:30 NZDT",
               "2026-12-14 07:30 NZDT",
               "2026-12-15 07:30 NZDT"
             ]

      assert Timing.next(weekdays, utc("2026-12-10T00:00:00Z")) == utc("2026-12-10T18:30:00Z")
    end

    test "finds a day that comes rarely, and gives up on one that never comes" do
      leap = schedule(~s(when: "0 12 29 2 *"))
      assert Timing.next(leap, utc("2028-03-01T00:00:00Z")) == utc("2032-02-29T12:00:00Z")

      never = schedule(~s(when: "0 12 31 2 *"))
      assert Timing.next(never, utc("2026-01-01T00:00:00Z")) == nil
    end
  end

  describe "21:00 stays 21:00 across both changes of the clocks" do
    test "in Toronto, where the clocks go forward in March and back in November" do
      daily = schedule(~s(when: "0 21 * * *"\ntz: America/Toronto))

      # Forward on Sunday 14 March 2027: UTC-5 becomes UTC-4.
      assert firings(daily, utc("2027-03-13T12:00:00Z"), 3, "America/Toronto") == [
               "2027-03-13 21:00 EST",
               "2027-03-14 21:00 EDT",
               "2027-03-15 21:00 EDT"
             ]

      assert Timing.next(daily, utc("2027-03-13T12:00:00Z")) == utc("2027-03-14T02:00:00Z")
      assert Timing.next(daily, utc("2027-03-14T12:00:00Z")) == utc("2027-03-15T01:00:00Z")

      # Back on Sunday 7 November 2027.
      assert firings(daily, utc("2027-11-06T12:00:00Z"), 3, "America/Toronto") == [
               "2027-11-06 21:00 EDT",
               "2027-11-07 21:00 EST",
               "2027-11-08 21:00 EST"
             ]

      assert Timing.next(daily, utc("2027-11-06T12:00:00Z")) == utc("2027-11-07T01:00:00Z")
      assert Timing.next(daily, utc("2027-11-07T12:00:00Z")) == utc("2027-11-08T02:00:00Z")
    end

    test "in Sydney, where summer is the other way round" do
      daily = schedule(~s(when: "0 21 * * *"\ntz: Australia/Sydney))

      # Back on Sunday 4 April 2027: UTC+11 becomes UTC+10.
      assert firings(daily, utc("2027-04-02T12:00:00Z"), 3, "Australia/Sydney") == [
               "2027-04-03 21:00 AEDT",
               "2027-04-04 21:00 AEST",
               "2027-04-05 21:00 AEST"
             ]

      assert Timing.next(daily, utc("2027-04-02T12:00:00Z")) == utc("2027-04-03T10:00:00Z")
      assert Timing.next(daily, utc("2027-04-03T12:00:00Z")) == utc("2027-04-04T11:00:00Z")

      # Forward on Sunday 3 October 2027.
      assert firings(daily, utc("2027-10-01T12:00:00Z"), 3, "Australia/Sydney") == [
               "2027-10-02 21:00 AEST",
               "2027-10-03 21:00 AEDT",
               "2027-10-04 21:00 AEDT"
             ]

      assert Timing.next(daily, utc("2027-10-01T12:00:00Z")) == utc("2027-10-02T11:00:00Z")
      assert Timing.next(daily, utc("2027-10-02T12:00:00Z")) == utc("2027-10-03T10:00:00Z")
    end

    test "in London, which changes on other days than Toronto" do
      daily = schedule(~s(when: "0 21 * * *"\ntz: Europe/London))

      # Forward on Sunday 28 March 2027, two weeks after Toronto.
      assert Timing.next(daily, utc("2027-03-14T12:00:00Z")) == utc("2027-03-14T21:00:00Z")
      assert Timing.next(daily, utc("2027-03-28T12:00:00Z")) == utc("2027-03-28T20:00:00Z")
      # Back on Sunday 31 October 2027.
      assert Timing.next(daily, utc("2027-10-31T12:00:00Z")) == utc("2027-10-31T21:00:00Z")
    end

    test "in a zone with no daylight saving nothing moves" do
      daily = schedule(~s(when: "0 21 * * *"\ntz: Asia/Kolkata))

      for day <- ["2027-03-14", "2027-07-01", "2027-11-07"] do
        assert Timing.next(daily, utc("#{day}T00:00:00Z")) == utc("#{day}T15:30:00Z")
      end
    end
  end

  describe "a time the clocks skip when they go forward" do
    # In Toronto on 14 March 2027, 02:00 EST becomes 03:00 EDT, so there
    # is no 02:30. That moment is 07:00 UTC.
    test "fires once, at the first instant that exists after it" do
      nightly = schedule(~s(when: "30 2 * * *"\ntz: America/Toronto))

      assert firings(nightly, utc("2027-03-13T00:00:00Z"), 3, "America/Toronto") == [
               "2027-03-13 02:30 EST",
               "2027-03-14 03:00 EDT",
               "2027-03-15 02:30 EDT"
             ]

      assert Timing.next(nightly, utc("2027-03-14T00:00:00Z")) == utc("2027-03-14T07:00:00Z")
      # Once: after that firing the next is the day after.
      assert Timing.next(nightly, utc("2027-03-14T07:00:00Z")) == utc("2027-03-15T06:30:00Z")
    end

    test "fires once when a time that does exist falls on the same instant" do
      both = schedule(~s(when: "0,30 2,3 * * *"\ntz: America/Toronto))

      # 02:00 and 02:30 are both skipped and both come to 03:00, which is
      # also a firing in its own right.
      assert firings(both, utc("2027-03-14T06:00:00Z"), 3, "America/Toronto") == [
               "2027-03-14 03:00 EDT",
               "2027-03-14 03:30 EDT",
               "2027-03-15 02:00 EDT"
             ]
    end

    test "holds for a schedule that fires once" do
      once = schedule("at: 2027-03-14T02:30\ntz: America/Toronto")
      assert Timing.next(once, utc("2027-03-01T00:00:00Z")) == utc("2027-03-14T07:00:00Z")
      assert Timing.next(once, utc("2027-03-14T07:00:00Z")) == nil
    end

    test "holds in the southern hemisphere" do
      # In Sydney on 3 October 2027, 02:00 AEST becomes 03:00 AEDT.
      nightly = schedule(~s(when: "30 2 * * *"\ntz: Australia/Sydney))
      assert Timing.next(nightly, utc("2027-10-02T12:00:00Z")) == utc("2027-10-02T16:00:00Z")

      assert firings(nightly, utc("2027-10-02T12:00:00Z"), 2, "Australia/Sydney") == [
               "2027-10-03 03:00 AEDT",
               "2027-10-04 02:30 AEDT"
             ]
    end
  end

  describe "a time that comes twice when the clocks go back" do
    # In Toronto on 7 November 2027, 02:00 EDT becomes 01:00 EST, so 01:30
    # comes at 05:30 UTC and again at 06:30 UTC.
    test "fires once, at the first of the two" do
      nightly = schedule(~s(when: "30 1 * * *"\ntz: America/Toronto))

      assert Timing.next(nightly, utc("2027-11-07T00:00:00Z")) == utc("2027-11-07T05:30:00Z")

      assert firings(nightly, utc("2027-11-06T12:00:00Z"), 2, "America/Toronto") == [
               "2027-11-07 01:30 EDT",
               "2027-11-08 01:30 EST"
             ]

      # Between the two 01:30s the second is not a firing.
      assert Timing.next(nightly, utc("2027-11-07T06:00:00Z")) == utc("2027-11-08T06:30:00Z")
    end

    test "holds for a schedule that fires once" do
      once = schedule("at: 2027-11-07T01:30\ntz: America/Toronto")
      assert Timing.next(once, utc("2027-11-01T00:00:00Z")) == utc("2027-11-07T05:30:00Z")
      assert Timing.next(once, utc("2027-11-07T05:30:00Z")) == nil
    end

    test "holds in the southern hemisphere" do
      # In Sydney on 4 April 2027, 03:00 AEDT becomes 02:00 AEST.
      nightly = schedule(~s(when: "30 2 * * *"\ntz: Australia/Sydney))

      assert firings(nightly, utc("2027-04-03T00:00:00Z"), 2, "Australia/Sydney") == [
               "2027-04-04 02:30 AEDT",
               "2027-04-05 02:30 AEST"
             ]
    end

    test "an expression for every hour fires in both, since both hours pass" do
      hourly = schedule(~s(when: "0 * * * *"\ntz: America/Toronto))

      assert firings(hourly, utc("2027-11-07T04:30:00Z"), 4, "America/Toronto") == [
               "2027-11-07 01:00 EDT",
               "2027-11-07 01:00 EST",
               "2027-11-07 02:00 EST",
               "2027-11-07 03:00 EST"
             ]
    end
  end

  describe "schedules that do not go by the clock" do
    test "an interval is counted in seconds, whatever the zone" do
      every = schedule("every: 30m\ntz: America/Toronto")
      assert Timing.next(every, utc("2027-03-14T06:45:00Z")) == utc("2027-03-14T07:15:00Z")

      # A day is 24 hours, also on the night the clocks change.
      daily = schedule("every: 1d\ntz: America/Toronto")
      assert Timing.next(daily, utc("2027-03-13T12:00:00Z")) == utc("2027-03-14T12:00:00Z")
    end

    test "an instant in UTC is that instant, whatever tz says" do
      once = schedule("at: 2026-12-20T14:00:00Z\ntz: Australia/Sydney")
      assert once.trigger == {:at, utc("2026-12-20T14:00:00Z")}
      assert Timing.next(once, utc("2026-12-01T00:00:00Z")) == utc("2026-12-20T14:00:00Z")
      assert Timing.next(once, utc("2026-12-20T14:00:00Z")) == nil
    end

    test "a time on the clock that fires once is in the schedule's zone" do
      once = schedule("at: 2026-12-20T09:00\ntz: America/Toronto")
      assert Timing.next(once, utc("2026-12-01T00:00:00Z")) == utc("2026-12-20T14:00:00Z")
    end
  end

  describe "the machine's zone" do
    # The whole suite is also run with TZ set to zones other than UTC,
    # where the answers here have to be the same. This test is the guard
    # that stays in the suite: no scheduling code may ask the machine for
    # its local time or its zone.
    test "is never asked for" do
      local_time = [
        ":calendar.local_time",
        ":calendar.universal_time_to_local_time",
        ":calendar.local_time_to_universal_time",
        ":erlang.localtime",
        ":erlang.universaltime_to_localtime",
        "NaiveDateTime.local_now",
        "System.get_env(\"TZ\")",
        "/etc/localtime"
      ]

      files =
        Path.wildcard("lib/joseph/schedules/*.ex") ++
          ["lib/joseph/schedules.ex", "lib/joseph/mcp/schedule_tools.ex"]

      assert length(files) > 5

      for file <- files, call <- local_time do
        refute File.read!(file) =~ call, "#{file} reads the machine's local time with #{call}"
      end
    end

    test "has no say in the answers" do
      daily = schedule(~s(when: "0 21 * * *"\ntz: America/Toronto))
      assert Timing.next(daily, utc("2027-07-01T12:00:00Z")) == utc("2027-07-02T01:00:00Z")
      assert Timing.next(daily, utc("2027-01-01T12:00:00Z")) == utc("2027-01-02T02:00:00Z")

      plain = schedule(~s(when: "0 21 * * *"))
      assert Timing.next(plain, utc("2027-07-01T12:00:00Z")) == utc("2027-07-01T21:00:00Z")
    end
  end

  describe "Cron.parse/1" do
    test "reads lists, ranges, steps and names" do
      assert {:ok, cron} = Cron.parse("*/15 9-17 1,15 jan-mar MON-FRI")
      assert cron.minutes == [0, 15, 30, 45]
      assert cron.hours == Enum.to_list(9..17)
      assert cron.days == [1, 15]
      assert cron.months == [1, 2, 3]
      assert cron.weekdays == [1, 2, 3, 4, 5]

      assert {:ok, %{minutes: [5, 25, 45]}} = Cron.parse("5/20 * * * *")
      assert {:ok, %{weekdays: [0]}} = Cron.parse("0 0 * * 7")
      assert {:ok, %{weekdays: [0, 6]}} = Cron.parse("0 0 * * 6-7")
    end

    test "refuses what cron does not have" do
      for bad <- [
            "60 * * * *",
            "* 24 * * *",
            "* * 0 * *",
            "* * * 13 *",
            "* * * * 8",
            "* * * * FUNDAY",
            "*/0 * * * *",
            "5-1 * * * *",
            "1,,2 * * * *",
            "* * * *",
            "never"
          ] do
        assert {:error, problem} = Cron.parse(bad)
        assert is_binary(problem)
      end
    end

    test "takes either day when both the day of the month and of the week are given" do
      {:ok, either} = Cron.parse("0 0 13 * FRI")
      # Friday 11 December 2026 and Sunday 13 December 2026.
      assert Cron.day?(either, ~D[2026-12-11])
      assert Cron.day?(either, ~D[2026-12-13])
      refute Cron.day?(either, ~D[2026-12-12])

      {:ok, weekday} = Cron.parse("0 0 * * FRI")
      assert Cron.day?(weekday, ~D[2026-12-11])
      refute Cron.day?(weekday, ~D[2026-12-13])
    end
  end

  describe "Zone" do
    test "knows IANA names and nothing else" do
      for zone <- ["America/Toronto", "Europe/London", "Asia/Kolkata", "Etc/UTC", "UTC"] do
        assert Zone.valid?(zone)
      end

      for zone <- ["Toronto", "america/toronto", "EST5", "-05:00", "", "Etc/Unknown", nil, 5] do
        refute Zone.valid?(zone)
      end
    end

    test "says an instant as the clock shows it, and in UTC" do
      assert Zone.describe(utc("2026-12-10T02:00:00Z"), "America/Toronto") == %{
               local: "Wed 9 Dec 2026 21:00 EST (UTC-05:00)",
               utc: "2026-12-10T02:00:00Z",
               time_zone: "America/Toronto"
             }

      assert %{local: "Thu 1 Jul 2027 06:30 IST (UTC+05:30)"} =
               Zone.describe(utc("2027-07-01T01:00:00Z"), "Asia/Kolkata")
    end
  end
end
