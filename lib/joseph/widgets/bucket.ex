defmodule Joseph.Widgets.Bucket do
  @moduledoc """
  Buckets for a widget's chart: the points of a series gathered into
  periods of the clock in the widget's zone, each period one point.

  A chart's `bucket` is `{"every": "1d", "op": "sum"}`. A bucket of `d` or
  `w` is a run of whole days on the clock in the zone, from midnight to
  midnight, so a day is 23 or 25 hours long where the clocks change.
  Weeks begin on a Monday, and a bucket of several days or weeks is
  counted from Monday 3 January 2000, so the same dates always fall
  together. A bucket of `s`, `m` or `h` divides a day (the spec refuses
  one that does not), and is a period of the clock too: a point is put in
  the period its time on the clock falls in, and the period begins at the
  first instant the clock shows its start, or where the clocks go
  forward past it. In the hour that is repeated when the clocks go back,
  an hour's bucket is two buckets, one for each pass, since each is an
  hour of readings.

  `op` makes one figure of the readings in a bucket: `sum`, `avg`,
  `min`, `max`, `last` (the latest reading) or `count` (how many there
  are). A bucket with no readings has no point.

  Every instant here is UTC, and every zone is an IANA name.
  """

  alias Joseph.Schedules.Zone
  alias Joseph.Widgets.Spec

  @day 86_400
  @ops ~w(sum avg min max last count)
  # Monday 3 January 2000, which buckets of several days or weeks count from.
  @anchor ~D[2000-01-03]

  @doc "The ways a bucket makes one figure of its readings."
  def ops, do: @ops

  @doc """
  Whether `every` may be a bucket's length: a duration such as `1d` whose
  unit is a day or a week, or one of seconds, minutes or hours that
  divides a day.
  """
  def every?(every) do
    case Spec.seconds(every) do
      nil -> false
      seconds when rem(seconds, @day) == 0 -> true
      seconds -> rem(@day, seconds) == 0
    end
  end

  @doc """
  The bucket a spec's `{"every", "op"}` describes, or `nil`:
  `%{days: n}` for whole days, `%{seconds: n}` for a part of a day, with
  `:op`.
  """
  def parse(%{"every" => every, "op" => op}) when op in @ops do
    case Spec.seconds(every) do
      nil -> nil
      seconds when rem(seconds, @day) == 0 -> %{days: div(seconds, @day), op: op}
      seconds -> if rem(@day, seconds) == 0, do: %{seconds: seconds, op: op}
    end
  end

  def parse(_bucket), do: nil

  @doc """
  The points gathered into buckets, as `[{start, figure}]` in order of
  time, where `start` is the instant the bucket begins.
  """
  def apply(points, bucket, zone) do
    points
    |> Enum.group_by(fn {at, _v} -> start(at, bucket, zone) end, fn {_at, v} -> v end)
    |> Enum.map(fn {start, values} -> {start, figure(values, bucket.op)} end)
    |> Enum.sort_by(fn {start, _v} -> DateTime.to_unix(start) end)
  end

  defp figure(values, "sum"), do: Enum.sum(values)
  defp figure(values, "avg"), do: Enum.sum(values) / length(values)
  defp figure(values, "min"), do: Enum.min(values)
  defp figure(values, "max"), do: Enum.max(values)
  defp figure(values, "last"), do: List.last(values)
  defp figure(values, "count"), do: length(values)

  @doc "The instant the bucket holding `at` begins."
  def start(%DateTime{} = at, %{days: n}, zone) do
    date = at |> Zone.local(zone) |> DateTime.to_date()
    index = Integer.floor_div(Date.diff(date, @anchor), n)
    midnight(Date.add(@anchor, index * n), zone)
  end

  def start(%DateTime{} = at, %{seconds: seconds}, zone) do
    local = Zone.local(at, zone)
    naive = DateTime.to_naive(local)
    {since_midnight, _} = NaiveDateTime.to_time(naive) |> Time.to_seconds_after_midnight()
    floored = NaiveDateTime.new!(NaiveDateTime.to_date(naive), ~T[00:00:00])
    floored = NaiveDateTime.add(floored, since_midnight - rem(since_midnight, seconds))

    # The clock shows the start once as a rule. In the repeated hour it
    # shows it twice, and the bucket is the pass that `at` is in.
    floored
    |> Zone.instants(zone)
    |> Enum.filter(&(DateTime.compare(&1, at) != :gt))
    |> List.last()
    |> Kernel.||(hd(Zone.instants(floored, zone)))
  end

  @doc "The instant the bucket after the one beginning at `start` begins."
  def next(%DateTime{} = start, %{days: n}, zone) do
    start |> Zone.local(zone) |> DateTime.to_date() |> Date.add(n) |> midnight(zone)
  end

  # A part of a day: its length on, then the start of the bucket there,
  # trying an hour further where a change of the clocks lands back in the
  # same bucket.
  def next(%DateTime{} = start, %{seconds: seconds} = bucket, zone) do
    Enum.reduce_while(0..3, nil, fn extra, _ ->
      candidate = start(DateTime.add(start, seconds + extra * 3600), bucket, zone)

      if DateTime.compare(candidate, start) == :gt,
        do: {:halt, candidate},
        else: {:cont, DateTime.add(start, seconds + 3600)}
    end)
  end

  @doc """
  The starts of the buckets from the one holding `from` to the one
  holding `to`, at most `max` of them, the latest kept.
  """
  def starts(%DateTime{} = from, %DateTime{} = to, bucket, zone, max \\ 400) do
    last = start(to, bucket, zone)

    from
    |> start(bucket, zone)
    |> Stream.iterate(&next(&1, bucket, zone))
    |> Stream.take_while(&(DateTime.compare(&1, last) != :gt))
    |> Enum.take(-max)
  end

  # Midnight on `date` in `zone`, or where the clocks go forward past it.
  defp midnight(date, zone),
    do: date |> NaiveDateTime.new!(~T[00:00:00]) |> Zone.instants(zone) |> hd()

  @doc """
  The words for a bucket, such as `daily totals` or `averages per 2
  hours`, for a chart's summary.
  """
  def words(%{"every" => every, "op" => op}) do
    period =
      case Regex.run(~r/\A(\d+)([smhdw])\z/, every) do
        [_, "1", "d"] -> {:adjective, "daily"}
        [_, "1", "w"] -> {:adjective, "weekly"}
        [_, "1", "h"] -> {:adjective, "hourly"}
        [_, "1", unit] -> {:per, unit_word(unit)}
        [_, n, unit] -> {:per, "#{n} #{unit_word(unit)}s"}
      end

    case period do
      {:adjective, word} -> word <> " " <> op_words(op)
      {:per, words} -> op_words(op) <> " per " <> words
    end
  end

  defp op_words("sum"), do: "totals"
  defp op_words("avg"), do: "averages"
  defp op_words("min"), do: "lows"
  defp op_words("max"), do: "highs"
  defp op_words("last"), do: "last readings"
  defp op_words("count"), do: "counts"

  defp unit_word("s"), do: "second"
  defp unit_word("m"), do: "minute"
  defp unit_word("h"), do: "hour"
  defp unit_word("d"), do: "day"
  defp unit_word("w"), do: "week"
end
