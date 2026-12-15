defmodule JosephWeb.ScheduleWords do
  @moduledoc """
  When a schedule fires, in words, for the schedules overlay: "Every Monday
  at 07:30", "Every 6 hours", "Once on Fri 1 Jan 2027 at 09:00".

  Times are on the 24-hour clock in the schedule's own zone, which the overlay
  names beside the words when it is not the browser's. A cron expression whose shape is not one of
  those described here comes back as it stands: a description is never
  given unless it says exactly when the schedule fires.

  Nothing else uses these words. `list_schedules` and `create_schedule`
  give a schedule's trigger as the file has it.
  """

  alias Joseph.Schedules
  alias Joseph.Schedules.{Cron, Schedule}

  # Monday first, as a British week begins.
  @week [1, 2, 3, 4, 5, 6, 0]
  @day_names %{
    0 => "Sunday",
    1 => "Monday",
    2 => "Tuesday",
    3 => "Wednesday",
    4 => "Thursday",
    5 => "Friday",
    6 => "Saturday"
  }
  @months ~w(January February March April May June July August September October November December)

  @doc """
  The schedule's trigger as the file has it: the cron expression, the
  interval (`every 6h`) or the instant (`once at 2027-01-01T09:00:00`).
  """
  def raw(%Schedule{trigger: {:cron, cron}}), do: cron
  def raw(%Schedule{trigger: {:every, seconds}}), do: "every " <> Schedules.interval(seconds)
  def raw(%Schedule{trigger: {:at, %DateTime{} = at}}), do: "once at " <> DateTime.to_iso8601(at)
  def raw(%Schedule{trigger: {:at, at}}), do: "once at " <> NaiveDateTime.to_iso8601(at)

  @doc """
  The schedule's trigger in words. For a cron expression it cannot put in
  words, the expression itself.
  """
  def describe(%Schedule{trigger: {:cron, cron}}), do: cron(cron)
  def describe(%Schedule{trigger: {:every, seconds}}), do: every(seconds)

  def describe(%Schedule{trigger: {:at, %DateTime{} = at}}),
    do: "Once on " <> date_and_time(at) <> " UTC"

  def describe(%Schedule{trigger: {:at, at}}), do: "Once on " <> date_and_time(at)

  @doc "Whether `describe/1` found words for the schedule, rather than giving its expression."
  def described?(%Schedule{} = schedule), do: describe(schedule) != raw(schedule)

  @doc "An interval in seconds in words: `Every 6 hours`, `Every minute`."
  def every(seconds) when is_integer(seconds) and seconds > 0 do
    {count, unit} =
      Enum.find_value(
        [{86_400, "day"}, {3600, "hour"}, {60, "minute"}, {1, "second"}],
        fn {size, unit} -> if rem(seconds, size) == 0, do: {div(seconds, size), unit} end
      )

    if count == 1, do: "Every #{unit}", else: "Every #{count} #{unit}s"
  end

  @doc """
  A cron expression in words, or the expression itself when it has a shape
  these words do not cover.
  """
  def cron(expression) when is_binary(expression) do
    with {:ok, cron} <- Cron.parse(expression),
         {:ok, days} <- days(cron),
         {:ok, words} <- words(cron, days) do
      words
    else
      _ -> expression
    end
  end

  ## The time of day

  defp words(cron, days) do
    minutes = cron.minutes
    hours = cron.hours

    cond do
      length(minutes) * length(hours) <= 4 ->
        times = for hour <- hours, minute <- minutes, do: clock(hour, minute)
        {:ok, days.lead <> " at " <> list(times)}

      true ->
        with {:ok, repeat} <- repeat(minutes, hours), do: {:ok, join(repeat, days.trail)}
    end
  end

  # More than four times a day.
  defp repeat(minutes, hours) do
    all_hours? = hours == Enum.to_list(0..23)

    cond do
      all_hours? -> hourly(minutes)
      true -> within(minutes, hours)
    end
  end

  defp hourly(minutes) do
    case {minutes, step_from_zero(minutes, 60)} do
      {_, 1} ->
        {:ok, "Every minute"}

      {_, step} when is_integer(step) and length(minutes) > 1 ->
        {:ok, "Every #{step} minutes"}

      {[0], _} ->
        {:ok, "Every hour, on the hour"}

      {[minute], _} ->
        {:ok, "Every hour at #{minute} minutes past"}

      {minutes, _} when length(minutes) <= 4 ->
        {:ok, "Every hour at #{list(minutes)} minutes past"}

      _ ->
        :error
    end
  end

  # Hours that are not all of them: a run with a step, at the same minute
  # of each, or a run of consecutive hours with minutes evenly spaced.
  defp within([minute], hours) do
    case step(hours) do
      {:ok, 1} ->
        {:ok, "Every hour from #{range(hours, minute, minute)}"}

      {:ok, step} ->
        {:ok, "Every #{step} hours from #{range(hours, minute, minute)}"}

      :error ->
        :error
    end
  end

  defp within(minutes, hours) do
    with {:ok, 1} <- step(hours),
         step when is_integer(step) <- step_from_zero(minutes, 60) do
      what = if step == 1, do: "Every minute", else: "Every #{step} minutes"
      {:ok, "#{what} from #{range(hours, hd(minutes), List.last(minutes))}"}
    else
      _ -> :error
    end
  end

  defp range(hours, first, last),
    do: "#{clock(hd(hours), first)} to #{clock(List.last(hours), last)}"

  # The step of values evenly spaced from 0 to the end of a field of size
  # `size`, such as `*/15`, or nil.
  defp step_from_zero([0 | _] = values, size) do
    case step(values) do
      {:ok, step} when rem(size, step) == 0 and length(values) == div(size, step) -> step
      _ -> nil
    end
  end

  defp step_from_zero(_values, _size), do: nil

  # The common difference of two or more values, or `:error`.
  defp step([first, second | _] = values) do
    step = second - first
    if values == Enum.to_list(first..List.last(values)//step), do: {:ok, step}, else: :error
  end

  defp step(_values), do: :error

  defp join(repeat, ""), do: repeat
  defp join(repeat, trail), do: repeat <> " " <> trail

  ## The days

  # Two ways to say the days: `lead` begins a sentence that a time of day
  # follows ("Every Monday" at 07:30), and `trail` follows a repeat
  # ("Every hour" on Mondays).
  defp days(cron) do
    all_days? = cron.days == Enum.to_list(1..31)
    all_weekdays? = cron.weekdays == Enum.to_list(0..6)

    with {:ok, in_months} <- months(cron.months) do
      cond do
        # With both fields restricted cron fires when either matches; with
        # one of them full, that is every day.
        cron.either_day? and (all_days? or all_weekdays?) -> {:ok, every_day(in_months)}
        cron.either_day? -> :error
        all_days? and all_weekdays? -> {:ok, every_day(in_months)}
        all_days? -> weekdays(cron.weekdays, in_months)
        all_weekdays? -> month_days(cron.days, in_months)
        true -> :error
      end
    end
  end

  defp every_day(nil), do: %{lead: "Every day", trail: ""}
  defp every_day(months), do: %{lead: "Every day " <> months.in, trail: months.in}

  defp weekdays(weekdays, in_months) do
    ordered = Enum.filter(@week, &(&1 in weekdays))
    names = Enum.map(ordered, &@day_names[&1])

    {lead, trail} =
      cond do
        ordered == [1, 2, 3, 4, 5] ->
          {"Every weekday", "on weekdays"}

        length(ordered) >= 4 and consecutive?(ordered) ->
          span = "from #{hd(names)} to #{List.last(names)}"
          {"Every day " <> span, span}

        true ->
          {"Every " <> list(names), "on " <> list(Enum.map(names, &(&1 <> "s")))}
      end

    suffix = if in_months, do: " " <> in_months.in, else: ""
    {:ok, %{lead: lead <> suffix, trail: trail <> suffix}}
  end

  defp consecutive?(ordered) do
    positions = Enum.map(ordered, fn day -> Enum.find_index(@week, &(&1 == day)) end)
    positions == Enum.to_list(hd(positions)..List.last(positions))
  end

  defp month_days(days, in_months) do
    of = if in_months, do: in_months.of, else: "of every month"

    cond do
      length(days) <= 4 ->
        text = "on the #{list(Enum.map(days, &ordinal/1))} #{of}"
        {:ok, %{lead: capitalise(text), trail: text}}

      step(days) == {:ok, 1} ->
        text = "from the #{ordinal(hd(days))} to the #{ordinal(List.last(days))} #{of}"
        {:ok, %{lead: "Every day " <> text, trail: text}}

      true ->
        :error
    end
  end

  # The months a schedule is limited to, said after days of the week
  # (`in`) and after days of the month (`of`), or nil for every month.
  defp months(months) do
    names = Enum.map(months, &Enum.at(@months, &1 - 1))

    cond do
      length(months) == 12 ->
        {:ok, nil}

      length(months) <= 4 ->
        {:ok, %{in: "in " <> list(names), of: "of " <> list(names)}}

      step(months) == {:ok, 1} ->
        span = "from #{hd(names)} to #{List.last(names)}"
        {:ok, %{in: span, of: "of every month " <> span}}

      true ->
        :error
    end
  end

  ## Words

  defp clock(hour, minute), do: pad(hour) <> ":" <> pad(minute)

  defp pad(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")

  defp date_and_time(at) do
    time = if at.second == 0, do: "%H:%M", else: "%H:%M:%S"
    Calendar.strftime(at, "%a %-d %b %Y at " <> time)
  end

  defp ordinal(n) when n in [11, 12, 13], do: "#{n}th"
  defp ordinal(n) when rem(n, 10) == 1, do: "#{n}st"
  defp ordinal(n) when rem(n, 10) == 2, do: "#{n}nd"
  defp ordinal(n) when rem(n, 10) == 3, do: "#{n}rd"
  defp ordinal(n), do: "#{n}th"

  defp capitalise(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp list([one]), do: to_string(one)

  defp list(items),
    do: Enum.join(Enum.drop(items, -1), ", ") <> " and " <> to_string(List.last(items))
end
