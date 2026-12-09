defmodule Joseph.Schedules.Timing do
  @moduledoc """
  When a schedule fires next.

  Everything here takes an instant in UTC and gives one back. A schedule
  that names times on the clock (`when`, and an `at` with no `Z`) names
  them in its own zone, `tz`, and each firing is worked out from the
  clock time and the zone afresh, so `0 21 * * *` in `America/Toronto`
  is 21:00 there in winter and in summer, and is a different instant in
  UTC in each. Nothing reads the machine's zone or its local time.

  The two days a year on which a zone's clocks change are handled like
  this:

    * A time the clocks skip when they go forward (02:30 on a night when
      02:00 becomes 03:00) fires once, at the moment of the change, which
      is the first instant after it that exists.
    * A time that comes twice when the clocks go back (01:30 on a night
      when 02:00 becomes 01:00) fires once, at the first of the two. A
      cron expression whose hour field begins with `*` is the exception:
      it means every hour that passes, so it fires in both.

  `every` is a plain interval and an `at` that ends in `Z` is an instant,
  and neither has anything to do with a zone.
  """

  alias Joseph.Schedules.{Cron, Schedule, Zone}

  # How far ahead to look for a day a cron expression fires on. A leap
  # day comes round within eight years.
  @horizon_days 366 * 8 + 2

  @doc """
  The first instant after `after_utc` at which `schedule` fires, in UTC,
  or `nil` if it never will. For `every`, `after_utc` is the firing the
  interval is counted from.
  """
  def next(%Schedule{trigger: {:every, seconds}}, %DateTime{} = after_utc) do
    after_utc |> Zone.to_utc() |> DateTime.add(seconds, :second)
  end

  def next(%Schedule{trigger: {:at, %DateTime{} = at}}, %DateTime{} = after_utc) do
    later(Zone.to_utc(at), after_utc)
  end

  def next(%Schedule{trigger: {:at, %NaiveDateTime{} = at}, tz: zone}, %DateTime{} = after_utc) do
    at |> Zone.instants(zone) |> hd() |> later(after_utc)
  end

  def next(%Schedule{trigger: {:cron, expression}, tz: zone}, %DateTime{} = after_utc) do
    {:ok, cron} = Cron.parse(expression)
    times = Cron.times(cron)
    today = after_utc |> Zone.local(zone) |> DateTime.to_date()

    0..@horizon_days
    |> Stream.map(&Date.add(today, &1))
    |> Stream.filter(&Cron.day?(cron, &1))
    |> Enum.find_value(fn date ->
      times
      |> Enum.flat_map(&on_clock(cron, NaiveDateTime.new!(date, &1), zone))
      |> Enum.filter(&(DateTime.compare(&1, after_utc) == :gt))
      |> Enum.min(DateTime, fn -> nil end)
    end)
  end

  # A time in the repeated hour fires at its first instant, unless the
  # expression asks for every hour.
  defp on_clock(cron, naive, zone) do
    case Zone.instants(naive, zone) do
      [first, _second] = both -> if cron.any_hour?, do: both, else: [first]
      one -> one
    end
  end

  defp later(at, after_utc), do: if(DateTime.compare(at, after_utc) == :gt, do: at)
end
