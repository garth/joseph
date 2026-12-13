defmodule Joseph.WidgetBucketTest do
  use ExUnit.Case, async: true

  alias Joseph.Widgets.Bucket

  @london "Europe/London"

  defp at(text) do
    {:ok, at, 0} = DateTime.from_iso8601(text)
    at
  end

  defp bucket(every, op \\ "sum"), do: Bucket.parse(%{"every" => every, "op" => op})

  defp iso(list), do: Enum.map(list, fn {t, v} -> {DateTime.to_iso8601(t), v} end)

  describe "which lengths may be a bucket" do
    test "days and weeks, and parts of a day that divide it" do
      for every <- ~w(1d 2d 1w 4w 1h 6h 12h 15m 90m 30s), do: assert(Bucket.every?(every))
      for every <- ~w(7h 5h 7m 0d 1x), do: refute(Bucket.every?(every))
      assert Bucket.parse(%{"every" => "7h", "op" => "sum"}) == nil
      assert Bucket.parse(%{"every" => "1d", "op" => "median"}) == nil
      assert Bucket.parse(%{"every" => "1w", "op" => "avg"}) == %{days: 7, op: "avg"}
      assert Bucket.parse(%{"every" => "15m", "op" => "max"}) == %{seconds: 900, op: "max"}
    end
  end

  describe "daily buckets in a zone" do
    test "a day runs from local midnight, so a late meal in summer is the next day's" do
      points = [
        {at("2026-07-01T07:00:00Z"), 400},
        {at("2026-07-01T22:59:00Z"), 300},
        # 00:30 on 2 July in London.
        {at("2026-07-01T23:30:00Z"), 250},
        {at("2026-07-02T12:00:00Z"), 700}
      ]

      assert iso(Bucket.apply(points, bucket("1d"), @london)) == [
               {"2026-06-30T23:00:00Z", 700},
               {"2026-07-01T23:00:00Z", 950}
             ]

      # In UTC the 23:30 meal is still 1 July.
      assert iso(Bucket.apply(points, bucket("1d"), "Etc/UTC")) == [
               {"2026-07-01T00:00:00Z", 950},
               {"2026-07-02T00:00:00Z", 700}
             ]
    end

    test "the day the clocks go forward is 23 hours long" do
      day = bucket("1d")
      start = Bucket.start(at("2026-03-29T12:00:00Z"), day, @london)
      assert DateTime.to_iso8601(start) == "2026-03-29T00:00:00Z"
      assert DateTime.to_iso8601(Bucket.next(start, day, @london)) == "2026-03-29T23:00:00Z"

      assert Bucket.start(at("2026-03-29T22:59:59Z"), day, @london) == start
      refute Bucket.start(at("2026-03-29T23:00:00Z"), day, @london) == start
    end

    test "the day the clocks go back is 25 hours long" do
      day = bucket("1d")
      start = Bucket.start(at("2026-10-25T12:00:00Z"), day, @london)
      assert DateTime.to_iso8601(start) == "2026-10-24T23:00:00Z"
      assert DateTime.to_iso8601(Bucket.next(start, day, @london)) == "2026-10-26T00:00:00Z"

      # Both passes of 01:30 are the same day.
      assert Bucket.start(at("2026-10-25T00:30:00Z"), day, @london) == start
      assert Bucket.start(at("2026-10-25T01:30:00Z"), day, @london) == start
    end

    test "a day whose midnight is skipped begins when the clocks change" do
      # Chile goes from 00:00 to 01:00 on 6 September 2026.
      start = Bucket.start(at("2026-09-06T15:00:00Z"), bucket("1d"), "America/Santiago")
      assert DateTime.to_iso8601(start) == "2026-09-06T04:00:00Z"
    end

    test "the starts of every day in a span, across a change of the clocks" do
      starts =
        Bucket.starts(
          at("2026-03-27T12:00:00Z"),
          at("2026-03-31T12:00:00Z"),
          bucket("1d"),
          @london
        )

      assert Enum.map(starts, &DateTime.to_iso8601/1) == [
               "2026-03-27T00:00:00Z",
               "2026-03-28T00:00:00Z",
               "2026-03-29T00:00:00Z",
               "2026-03-29T23:00:00Z",
               "2026-03-30T23:00:00Z"
             ]
    end

    test "starts keep only the latest when there are more than the most allowed" do
      starts =
        Bucket.starts(
          at("2026-01-01T12:00:00Z"),
          at("2026-12-31T12:00:00Z"),
          bucket("1d"),
          "Etc/UTC",
          10
        )

      assert length(starts) == 10
      assert DateTime.to_iso8601(List.last(starts)) == "2026-12-31T00:00:00Z"
    end
  end

  describe "weeks and runs of days" do
    test "a week begins on a Monday at local midnight" do
      week = bucket("1w")

      # Sunday 13 December 2026, late in the evening in New York.
      start = Bucket.start(at("2026-12-14T03:00:00Z"), week, "America/New_York")
      local = Joseph.Schedules.Zone.local(start, "America/New_York")
      assert Date.day_of_week(local) == 1
      assert DateTime.to_date(local) == ~D[2026-12-07]
      assert {local.hour, local.minute} == {0, 0}
    end

    test "runs of several days always fall the same way" do
      two = bucket("2d")
      a = Bucket.start(at("2026-12-10T12:00:00Z"), two, "Etc/UTC")
      b = Bucket.start(at("2026-12-11T12:00:00Z"), two, "Etc/UTC")
      c = Bucket.start(at("2026-12-12T12:00:00Z"), two, "Etc/UTC")
      assert a == b
      refute b == c
      assert DateTime.diff(c, b) == 2 * 86_400
    end
  end

  describe "parts of a day" do
    test "an hour's bucket in the repeated hour is two buckets, one for each pass" do
      points = [
        # 01:10 and 01:50 BST, then 01:10 GMT.
        {at("2026-10-25T00:10:00Z"), 1},
        {at("2026-10-25T00:50:00Z"), 2},
        {at("2026-10-25T01:10:00Z"), 4}
      ]

      assert iso(Bucket.apply(points, bucket("1h"), @london)) == [
               {"2026-10-25T00:00:00Z", 3},
               {"2026-10-25T01:00:00Z", 4}
             ]
    end

    test "six-hour buckets follow the clock across both changes" do
      six = bucket("6h")

      spring =
        Bucket.starts(at("2026-03-29T00:00:00Z"), at("2026-03-29T23:30:00Z"), six, @london)

      assert Enum.map(spring, &DateTime.to_iso8601/1) == [
               "2026-03-29T00:00:00Z",
               "2026-03-29T05:00:00Z",
               "2026-03-29T11:00:00Z",
               "2026-03-29T17:00:00Z",
               "2026-03-29T23:00:00Z"
             ]

      autumn =
        Bucket.starts(at("2026-10-24T23:00:00Z"), at("2026-10-26T00:30:00Z"), six, @london)

      assert Enum.map(autumn, &DateTime.to_iso8601/1) == [
               "2026-10-24T23:00:00Z",
               "2026-10-25T06:00:00Z",
               "2026-10-25T12:00:00Z",
               "2026-10-25T18:00:00Z",
               "2026-10-26T00:00:00Z"
             ]
    end

    test "a bucket that begins in the skipped hour begins when the clocks change" do
      # 03:30 BST is in the 02:00 to 04:00 bucket, whose start is skipped.
      start = Bucket.start(at("2026-03-29T02:30:00Z"), bucket("2h"), @london)
      assert DateTime.to_iso8601(start) == "2026-03-29T01:00:00Z"
    end

    test "a zone half an hour off UTC buckets by its own hours" do
      start = Bucket.start(at("2026-12-12T10:10:00Z"), bucket("1h"), "Asia/Kolkata")
      # 15:40 in Kolkata is in the 15:00 hour, 09:30 UTC.
      assert DateTime.to_iso8601(start) == "2026-12-12T09:30:00Z"
    end
  end

  describe "the figure for each bucket" do
    setup do
      points = [
        {at("2026-12-12T08:00:00Z"), 3},
        {at("2026-12-12T12:00:00Z"), 9},
        {at("2026-12-12T18:00:00Z"), 6},
        {at("2026-12-13T09:00:00Z"), 5}
      ]

      %{points: points}
    end

    test "sum, avg, min, max, last and count", %{points: points} do
      figures = fn op ->
        points |> Bucket.apply(bucket("1d", op), "Etc/UTC") |> Enum.map(&elem(&1, 1))
      end

      assert figures.("sum") == [18, 5]
      assert figures.("avg") == [6.0, 5.0]
      assert figures.("min") == [3, 5]
      assert figures.("max") == [9, 5]
      assert figures.("last") == [6, 5]
      assert figures.("count") == [3, 1]
    end

    test "no points, no buckets" do
      assert Bucket.apply([], bucket("1d"), @london) == []
    end
  end

  test "the words for a bucket" do
    assert Bucket.words(%{"every" => "1d", "op" => "sum"}) == "daily totals"
    assert Bucket.words(%{"every" => "1w", "op" => "avg"}) == "weekly averages"
    assert Bucket.words(%{"every" => "2h", "op" => "max"}) == "highs per 2 hours"
    assert Bucket.words(%{"every" => "1m", "op" => "count"}) == "counts per minute"
  end
end
