defmodule Joseph.Usage.LimitMessage do
  @moduledoc """
  Reads the message a harness shows when a turn stops on a limit of the
  plan, such as Claude Code's

      You've hit your Fable limit · resets Dec 13, 9pm (America/New_York)

  for which limit it was and when it resets.

  Claude Code writes `You've hit your <name> limit`, then ` · resets ` and
  a time in its machine's zone, with the zone's name in brackets: a time
  alone (`9pm`, `9:30pm`) when the reset is within the day, and a month
  and day before it otherwise. Neither the wording nor the format is
  documented; they were read off Claude Code 2.1.331 and one real message.
  A name of `session` is the five-hour window and `weekly` the weekly
  one. Any other single word is taken to be a model with a weekly limit of
  its own, which is what the limits for one model in Claude Code's usage
  cache all are (`weekly_scoped`), so that part is inferred.

  Codex writes `You've hit your usage limit.` and a time to try again in
  the machine's local zone, with no zone's name, so no reset time is read
  from it: Codex's own sources give the exact one.
  """

  alias Joseph.Schedules.Zone

  # Each month by its full name, by its first three letters, or with a
  # full stop after those, and September as Sept too.
  @months ~w(january february march april may june july august september october november december)

  @doc """
  What `message` says about the limit that was hit, read at `now`: a map
  with `:limit` (the harness's name for it, or nil), `:key`, `:label`,
  `:model` and `:window_minutes` of the window it is (all nil when that is
  not known) and `:resets_at` (nil when the message gives no time that can
  be placed). Nil when the message does not say a limit was hit.
  """
  def parse(harness, message, now \\ DateTime.utc_now())

  def parse("codex", message, _now) when is_binary(message) do
    if message =~ ~r/hit your usage limit/i do
      %{limit: "usage", key: nil, label: nil, model: nil, window_minutes: nil, resets_at: nil}
    end
  end

  def parse(_harness, message, now) when is_binary(message) do
    case Regex.run(~r/hit your (.{1,40}?) limit/iu, message) do
      [_, name] ->
        name
        |> String.trim()
        |> window()
        |> Map.merge(%{limit: String.trim(name), resets_at: resets_at(message, now)})

      _ ->
        nil
    end
  end

  def parse(_harness, _message, _now), do: nil

  defp window(name) do
    case String.downcase(name) do
      "session" ->
        %{key: "five_hour", label: "5-hour", model: nil, window_minutes: 300}

      "5-hour" ->
        %{key: "five_hour", label: "5-hour", model: nil, window_minutes: 300}

      "weekly" ->
        %{key: "seven_day", label: "Weekly", model: nil, window_minutes: 10_080}

      slug ->
        if name =~ ~r/^[A-Z][A-Za-z0-9.]*$/u and slug not in ~w(usage fast) do
          %{
            key: "seven_day:" <> slug,
            label: "Weekly · " <> name,
            model: slug,
            window_minutes: 10_080
          }
        else
          %{key: nil, label: nil, model: nil, window_minutes: nil}
        end
    end
  end

  @time ~r/resets\s+(?:(?<month>[A-Za-z]+\.?)\s+(?<day>\d{1,2})(?:st|nd|rd|th)?,?\s+(?:at\s+)?)?(?<hour>\d{1,2})(?::(?<minute>\d{2}))?\s*(?<ampm>am|pm)?\s*\((?<zone>[^()\s]+)\)/iu

  @doc """
  When a message's `resets <time> (<zone>)` falls, after `now`, or nil.
  The message has no year, so the date is taken in the year that puts it
  nearest to `now`, and a time with no date is the next time the clock in
  that zone shows it. A time that comes twice, when the clocks go back,
  is the first of the two that is still to come. A month, an hour or a
  minute that cannot be is no time at all.
  """
  def resets_at(message, now \\ DateTime.utc_now()) when is_binary(message) do
    with %{"zone" => zone} = parts <- Regex.named_captures(@time, message),
         true <- Zone.valid?(zone),
         {:ok, time} <- clock(parts),
         {:ok, month} <- month(parts["month"]) do
      local_now = Zone.local(now, zone)

      case month do
        nil -> next_time(local_now, time, zone)
        month -> on_date(local_now, month, String.to_integer(parts["day"]), time, zone)
      end
    else
      _ -> nil
    end
  end

  defp clock(%{"hour" => hour, "minute" => minute, "ampm" => ampm}) do
    hour = String.to_integer(hour)
    minute = if minute == "", do: 0, else: String.to_integer(minute)

    hour =
      case String.downcase(ampm) do
        _ when hour > 23 -> nil
        "" -> hour
        _ when hour not in 1..12 -> nil
        "am" when hour == 12 -> 0
        "am" -> hour
        "pm" when hour == 12 -> 12
        "pm" -> hour + 12
      end

    if hour, do: Time.new(hour, minute, 0), else: :error
  end

  defp month(""), do: {:ok, nil}

  defp month(name) do
    name = name |> String.downcase() |> String.trim_trailing(".")

    case Enum.find_index(@months, &(name in [&1, String.slice(&1, 0, 3)])) do
      nil when name == "sept" -> {:ok, 9}
      nil -> :error
      index -> {:ok, index + 1}
    end
  end

  defp next_time(local_now, time, zone) do
    today = DateTime.to_date(local_now)

    [today, Date.add(today, 1)]
    |> Enum.flat_map(&instants(&1, time, zone))
    |> Enum.find(&(DateTime.compare(&1, local_now) != :lt))
  end

  # The year whose date is nearest, and on that date the first instant
  # still to come, or the last if both have gone.
  defp on_date(local_now, month, day, time, zone) do
    year = local_now.year

    (year - 1)..(year + 1)
    |> Enum.flat_map(fn year ->
      case Date.new(year, month, day) do
        {:ok, date} -> [instants(date, time, zone)]
        _ -> []
      end
    end)
    |> Enum.reject(&(&1 == []))
    |> Enum.min_by(&abs(DateTime.diff(hd(&1), local_now)), fn -> [] end)
    |> then(fn instants ->
      Enum.find(instants, &(DateTime.compare(&1, local_now) != :lt)) || List.last(instants)
    end)
  end

  # Both instants of a time that comes twice, in order; none of one the
  # clocks skip.
  defp instants(date, time, zone) do
    date |> NaiveDateTime.new!(time) |> Zone.instants(zone)
  end
end
