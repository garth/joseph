defmodule JosephWeb.WidgetChart do
  @moduledoc """
  The geometry of a widget's chart or sparkline, worked out on the server
  from the points (`JosephWeb.WidgetComponents` draws it).

  The plot is an SVG whose view box is 1,000 units each way and is
  stretched to the box it sits in (`preserveAspectRatio="none"`), with
  strokes that do not stretch. So everything here is a position from 0 to
  1,000, and a label outside the SVG is placed at the same position as a
  percentage, which keeps text the size of the page's text at any width.

  A `window` keeps the points from that long before `now` up to `now`, and
  the plot spans exactly that. A line that runs in from a point before the
  window, or on to one after `now` (a target trend, say), is cut where it
  crosses the edge, at the value it has there, so it runs to the edge as
  the data does and a point far off neither stretches the axis nor leaves
  the plot. Without a window the plot spans the points, future ones
  included. Bars are placed in slots, one for each time any series has a
  point, and one for each time in `:slots` (the buckets of a bucketed
  chart, so that a period with no points shows as a gap).

  What is drawn is bounded whatever the data holds: a line, area or
  sparkline with more than 400 points is thinned to the lowest and
  highest in each of 199 equal stretches of time, with the first and the
  last, so that its shape and its peaks stay; a bar chart draws its latest
  400 slots. A figure beyond 10^300 either way is drawn at that bound.

  An area is a line with its fill down to zero, or to the series under it
  when the chart is stacked. Stacked series are added up at each time any
  of them has a point, a series with no point there counting as 0, and
  each is drawn from the total of those before it to the total with it.
  """

  alias Joseph.Widgets.Spec

  @size 1000

  # The most points drawn of one line, area or sparkline, and the most
  # slots of a bar chart: more than a plot can show apart.
  @max_points 400
  @max_bars 400

  # The most labels on the y axis, and the largest figure drawn.
  @max_ticks 12
  @bound 1.0e300

  defstruct lines: [],
            bars: [],
            refs: [],
            y_ticks: [],
            x_ticks: [],
            empty: true

  @doc """
  Works out a chart. `series` is a list of maps with `:points` (`[{at,
  v}]` sorted by time), `:index` (its colour, 1 to 6) and `:line`
  (`"solid"` or `"dashed"`) and optionally `:markers` (true for a dot
  at each point, left out above `Spec.max_marker_points/0` points). `opts`: `:kind` (`"line"`,
  `"bar"` or `"area"`), `:stack` (true to stack areas or bars), `:slots`
  (instants that get a bar's slot whether or not any series has a point
  there), `:window` (seconds or nil), `:now`, `:y_min`, `:y_max` and
  `:refs` (numbers).
  """
  def build(series, opts) do
    now = Keyword.fetch!(opts, :now)
    kind = Keyword.get(opts, :kind, "line")
    start = opts[:window] && DateTime.add(now, -opts[:window])
    stack? = Keyword.get(opts, :stack, false) and kind in ["area", "bar"]

    {shown, slots} =
      series
      |> Enum.map(&Map.put(&1, :points, &1.points |> bounded() |> visible(start, now, kind)))
      |> Enum.map(&Map.update!(&1, :points, fn points -> thin(points, kind) end))
      |> latest_slots(kind, Keyword.get(opts, :slots, []))

    shown = if stack?, do: stack(shown), else: shown
    inside = Enum.flat_map(shown, & &1.points)

    if inside == [] do
      %__MODULE__{}
    else
      refs = opts |> Keyword.get(:refs, []) |> Enum.map(&bound/1)

      bases =
        if stack?, do: Enum.flat_map(shown, &Enum.map(&1.base, fn {_, b} -> b end)), else: []

      {y0, y1, ticks} =
        y_range(
          Enum.map(inside, &elem(&1, 1)) ++ bases ++ refs,
          kind,
          opts[:y_min] && bound(opts[:y_min]),
          opts[:y_max] && bound(opts[:y_max])
        )

      y = fn v -> @size - (v - y0) / (y1 - y0) * @size end

      chart =
        case kind do
          "bar" ->
            bars(shown, y, y.(baseline(y0, y1)), slots, stack?)

          "area" ->
            lines(shown, x_range(inside, start, now), y, y.(baseline(y0, y1)))

          _line ->
            lines(shown, x_range(inside, start, now), y, nil)
        end

      %{
        chart
        | refs: Enum.map(refs, &round1(y.(&1))),
          y_ticks: Enum.map(ticks, &{round1(y.(&1)), &1}),
          empty: false
      }
    end
  end

  @doc """
  The points of one series as a chart or sparkline draws them over a
  `window` (seconds, or nil for none) ending at `now`: those inside it,
  and for a line or area its value where it crosses either edge, worked
  out from the points on each side. Bars take the points inside alone.
  """
  def visible(points, nil, _now, _kind), do: points

  def visible(points, window, now, kind) when is_integer(window),
    do: visible(points, DateTime.add(now, -window), now, kind)

  def visible(points, %DateTime{} = start, now, kind) do
    {before, rest} = Enum.split_while(points, &(DateTime.compare(elem(&1, 0), start) == :lt))
    {inside, later} = Enum.split_while(rest, &(DateTime.compare(elem(&1, 0), now) != :gt))

    if kind == "bar" do
      inside
    else
      left = edge(List.last(before), List.first(inside) || List.first(later), start)
      right = edge(List.last(inside) || List.last(before), List.first(later), now)
      List.wrap(left) ++ inside ++ List.wrap(right)
    end
  end

  @doc "The points of one series inside a `window` (seconds, or nil) ending at `now`."
  def in_window(points, nil, _now), do: points

  def in_window(points, window, now) do
    start = DateTime.add(now, -window)

    Enum.filter(points, fn {at, _v} ->
      DateTime.compare(at, start) != :lt and DateTime.compare(at, now) != :gt
    end)
  end

  # A line's value at `at`, between a point before it and one after it.
  defp edge({a, va}, {b, vb}, at) do
    {ta, tb, t} = {DateTime.to_unix(a), DateTime.to_unix(b), DateTime.to_unix(at)}

    if ta < t and t < tb, do: {at, va + (vb - va) * (t - ta) / (tb - ta)}
  end

  defp edge(_before, _after, _at), do: nil

  # A figure no further than the bound either way, so that the arithmetic
  # of the plot never leaves what a float holds.
  defp bounded(points), do: Enum.map(points, fn {at, v} -> {at, bound(v)} end)

  defp bound(v) when v > @bound, do: @bound
  defp bound(v) when v < -@bound, do: -@bound
  defp bound(v), do: v

  # A line with more points than a plot can show apart keeps its first and
  # last and, in each of equal stretches of time, its lowest and highest,
  # in their order, so that it keeps its shape and its peaks.
  defp thin(points, kind) when kind != "bar" and length(points) > @max_points do
    {first, _} = hd(points)
    {last, _} = List.last(points)
    t0 = DateTime.to_unix(first)
    span = max(DateTime.to_unix(last) - t0, 1)
    stretches = div(@max_points - 2, 2)

    middle =
      points
      |> Enum.slice(1..-2//1)
      |> Enum.chunk_by(fn {at, _} ->
        min(div((DateTime.to_unix(at) - t0) * stretches, span), stretches - 1)
      end)
      |> Enum.flat_map(fn chunk ->
        {low, high} = Enum.min_max_by(chunk, &elem(&1, 1))
        if low == high, do: [low], else: Enum.sort_by([low, high], &DateTime.to_unix(elem(&1, 0)))
      end)

    [hd(points) | middle] ++ [List.last(points)]
  end

  defp thin(points, _kind), do: points

  # A bar chart keeps its latest slots, with the points at them.
  defp latest_slots(series, "bar", extra) do
    times =
      series
      |> Enum.flat_map(fn s -> Enum.map(s.points, &DateTime.to_unix(elem(&1, 0))) end)
      |> Kernel.++(Enum.map(extra, &DateTime.to_unix/1))
      |> Enum.uniq()
      |> Enum.sort()

    if length(times) <= @max_bars do
      {series, extra}
    else
      from = Enum.at(times, -@max_bars)
      kept? = &(DateTime.to_unix(&1) >= from)

      {Enum.map(series, fn s -> %{s | points: Enum.filter(s.points, &kept?.(elem(&1, 0)))} end),
       Enum.filter(extra, kept?)}
    end
  end

  defp latest_slots(series, _kind, extra), do: {series, extra}

  # Each series' points made totals of it and those before it, at every
  # time any of them has a point, with `:base`, the total before it.
  defp stack(series) do
    times =
      series
      |> Enum.flat_map(fn s -> Enum.map(s.points, fn {at, _} -> DateTime.to_unix(at) end) end)
      |> Enum.uniq()
      |> Enum.sort()

    {stacked, _below} =
      Enum.map_reduce(series, Map.new(times, &{&1, 0}), fn s, below ->
        own = Map.new(s.points, fn {at, v} -> {DateTime.to_unix(at), v} end)
        above = Map.new(times, fn t -> {t, below[t] + Map.get(own, t, 0)} end)
        at = &DateTime.from_unix!/1

        {Map.merge(s, %{
           points: Enum.map(times, &{at.(&1), above[&1]}),
           base: Enum.map(times, &{at.(&1), below[&1]})
         }), above}
      end)

    stacked
  end

  # Where an area that is not stacked is filled down to: zero, or the
  # edge of the plot nearest it.
  defp baseline(y0, y1), do: 0 |> max(y0) |> min(y1)

  # With a window the plot spans it exactly, and otherwise the points.
  defp x_range(_points, %DateTime{} = start, now),
    do: {DateTime.to_unix(start), DateTime.to_unix(now)}

  defp x_range(points, nil, _now) do
    {x0, x1} = points |> Enum.map(fn {at, _} -> DateTime.to_unix(at) end) |> Enum.min_max()
    if x1 == x0, do: {x0 - 43_200, x1 + 43_200}, else: {x0, x1}
  end

  # The range shown on the y axis and the values to label on it. The range
  # runs from a round number below the values to one above, in steps of 1,
  # 2, 2.5 or 5 times a power of ten, so that the labels are round too. For
  # bars and areas it takes in zero, from below or above, so the bars and
  # the fill stand on it. An end the spec gives is kept as it is.
  defp y_range(values, kind, given_min, given_max) do
    {lo, hi} = Enum.min_max(values)
    {lo, hi} = if kind in ["bar", "area"], do: {min(lo, 0), max(hi, 0)}, else: {lo, hi}
    {lo, hi} = apart(lo, hi)

    step = nice((hi - lo) / 4)
    lo = given_min || Float.floor(lo / step) * step
    hi = given_max || Float.ceil(hi / step) * step
    {lo, hi} = apart(lo, hi)

    ticks =
      case !given_min and !given_max and ticks(hi, lo, step, [], @max_ticks) do
        [_, _ | _] = ticks -> ticks
        _ -> Enum.uniq([hi, (lo + hi) / 2, lo])
      end

    {lo, hi, Enum.map(ticks, &tidy_number/1)}
  end

  # Two ends that are apart: equal ones, or ones a float cannot tell
  # apart, are moved a tenth of their size (at least 1) apart.
  defp apart(lo, hi) do
    if hi > lo and (hi - lo) * 1.0 > 0,
      do: {lo, hi},
      else: {lo - max(abs(lo) * 0.1, 1), hi + max(abs(hi) * 0.1, 1)}
  end

  # The labels from the top down a step at a time: at most `left`, and
  # stopping where a step no longer moves the figure, as it does not when
  # the step is too small for a float that large to show.
  defp ticks(_at, _lo, _step, acc, 0), do: Enum.reverse(acc)

  defp ticks(at, lo, step, acc, left) do
    cond do
      at < lo - step / 1000 -> Enum.reverse(acc)
      at - step < at -> ticks(at - step, lo, step, [at | acc], left - 1)
      true -> Enum.reverse([at | acc])
    end
  end

  defp nice(raw) when raw <= 0, do: 1.0

  defp nice(raw) do
    magnitude = :math.pow(10, Float.floor(:math.log10(raw)))

    magnitude *
      case raw / magnitude do
        n when n <= 1 -> 1
        n when n <= 2 -> 2
        n when n <= 2.5 -> 2.5
        n when n <= 5 -> 5
        _ -> 10
      end
  end

  # A tick as a whole number when it is one, so that it reads 2,000 and not
  # 2,000.0000001.
  defp tidy_number(n) do
    rounded = Float.round(n * 1.0, 6)
    if rounded == Float.round(rounded), do: trunc(rounded), else: rounded
  end

  defp lines(series, {x0, x1}, y, floor) do
    x = fn at -> (DateTime.to_unix(at) - x0) / (x1 - x0) * @size end

    lines =
      for s <- series, s.points != [] do
        path =
          s.points
          |> Enum.with_index()
          |> Enum.map_join(" ", fn {{at, v}, i} ->
            "#{if i == 0, do: "M", else: "L"}#{num(x.(at))} #{num(y.(v))}"
          end)

        # A single point is drawn as a short level line, so it shows.
        path =
          if length(s.points) == 1,
            do: path <> " l0.01 0",
            else: path

        %{
          index: s.index,
          line: s.line,
          d: path,
          dots: dots(s, x, y),
          area: floor && area(s, x, y, floor)
        }
      end

    ticks =
      [x0, div(x0 + x1, 2), x1]
      |> Enum.map(&DateTime.from_unix!/1)
      |> Enum.zip([0, 500, @size])
      |> Enum.map(fn {at, pos} -> {pos, at} end)

    %__MODULE__{lines: lines, x_ticks: ticks}
  end

  # The fill under a line: along the points, then back along the series
  # under it when stacked, or along the floor.
  defp area(%{points: [_]}, _x, _y, _floor), do: nil

  defp area(%{points: points} = s, x, y, floor) do
    top = Enum.map(points, fn {at, v} -> {x.(at), y.(v)} end)

    under =
      case Map.get(s, :base) do
        nil -> [{elem(List.last(top), 0), floor}, {elem(hd(top), 0), floor}]
        base -> base |> Enum.reverse() |> Enum.map(fn {at, v} -> {x.(at), y.(v)} end)
      end

    (top ++ under)
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {{px, py}, i} ->
      "#{if i == 0, do: "M", else: "L"}#{num(px)} #{num(py)}"
    end)
    |> Kernel.<>(" Z")
  end

  # One zero-length subpath for each point; the SVG draws each as a round
  # dot with a stroke that does not stretch, so it stays a circle in a
  # stretched plot.
  defp dots(%{points: points} = s, x, y) do
    if Map.get(s, :markers, false) and length(points) <= Spec.max_marker_points() do
      Enum.map_join(points, " ", fn {at, v} -> "M#{num(x.(at))} #{num(y.(v))} l0.01 0" end)
    end
  end

  defp bars(series, y, zero, extra, stack?) do
    times =
      series
      |> Enum.flat_map(fn s -> Enum.map(s.points, fn {at, _} -> DateTime.to_unix(at) end) end)
      |> Kernel.++(Enum.map(extra, &DateTime.to_unix/1))
      |> Enum.uniq()
      |> Enum.sort()

    slots = length(times)
    slot = @size / slots
    position = times |> Enum.with_index() |> Map.new()
    groups = if stack?, do: 1, else: max(length(series), 1)
    width = slot * 0.72 / groups

    bars =
      for {s, g} <- Enum.with_index(series),
          {{at, v}, b} <- Enum.zip(s.points, Map.get(s, :base, Stream.cycle([nil]))),
          not stack? or v != elem(b, 1) do
        i = position[DateTime.to_unix(at)]
        left = i * slot + slot * 0.14 + if(stack?, do: 0, else: g * width)
        top = y.(v)
        base = if stack?, do: y.(elem(b, 1)), else: zero

        %{
          index: s.index,
          x: round1(left),
          y: round1(min(top, base)),
          width: round1(width),
          height: round1(abs(base - top))
        }
      end

    first = DateTime.from_unix!(hd(times))
    last = DateTime.from_unix!(List.last(times))

    ticks =
      if slots == 1,
        do: [{500, first}],
        else: [{round1(slot / 2), first}, {round1(@size - slot / 2), last}]

    %__MODULE__{bars: bars, x_ticks: ticks}
  end

  @doc """
  A sparkline's path over a box of 1,000 by 1,000, and the target's height
  in it, from points sorted by time.
  """
  def sparkline(points, window, now, target \\ nil) do
    start = window && DateTime.add(now, -window)
    target = target && bound(target)
    shown = points |> bounded() |> visible(start, now, "line") |> thin("line")

    if shown == [] do
      nil
    else
      values = Enum.map(shown, &elem(&1, 1)) ++ List.wrap(target)
      {lo, hi} = Enum.min_max(values)
      {lo, hi} = apart(lo, hi)
      pad = (hi - lo) * 0.1
      {y0, y1} = {lo - pad, hi + pad}
      y = fn v -> @size - (v - y0) / (y1 - y0) * @size end

      %{lines: [%{d: d}]} =
        lines([%{points: shown, index: 1, line: "solid"}], x_range(shown, start, now), y, nil)

      %{d: d, target: target && round1(y.(target))}
    end
  end

  # A dial, for a progress node drawn as a ring or a gauge: a circle from
  # the top, clockwise, or an open arc of 240 degrees from the lower left,
  # in a view box 120 units wide, at the centre (60, 60) with a radius of
  # 50. Positions along it are fractions from 0 to 1.
  @dials %{
    "ring" => %{start: -90, sweep: 360, height: 120},
    "gauge" => %{start: 150, sweep: 240, height: 100}
  }
  @radius 50

  @doc "A dial's view box, for `\"ring\"` or `\"gauge\"`."
  def dial_box(style), do: "0 0 120 #{@dials[style].height}"

  @doc """
  The path of a dial from the fraction `from` of the way round to `to`,
  as one or two arcs (an SVG arc cannot run the whole way round alone).
  """
  def dial_arc(style, from, to) do
    from = from |> max(0.0) |> min(1.0)
    to = to |> max(from) |> min(1.0)
    middle = (from + to) / 2
    {x, y} = dial_point(style, from, @radius)

    stops = if (to - from) * @dials[style].sweep > 180, do: [middle, to], else: [to]

    Enum.map_join(stops, " ", fn f ->
      {px, py} = dial_point(style, f, @radius)
      "A#{@radius} #{@radius} 0 0 1 #{num(px)} #{num(py)}"
    end)
    |> then(&"M#{num(x)} #{num(y)} #{&1}")
  end

  @doc """
  A tick across a dial at the fraction `at` of the way round, as `{x1,
  y1, x2, y2}`, from inside the stroke to just outside it.
  """
  def dial_tick(style, at) do
    {x1, y1} = dial_point(style, at, @radius - 9)
    {x2, y2} = dial_point(style, at, @radius + 9)
    {num(x1), num(y1), num(x2), num(y2)}
  end

  defp dial_point(style, f, r) do
    %{start: start, sweep: sweep} = @dials[style]
    angle = (start + sweep * f) * :math.pi() / 180
    {60 + r * :math.cos(angle), 60 + r * :math.sin(angle)}
  end

  defp round1(n), do: Float.round(n * 1.0, 1)

  @doc """
  A position as SVG and CSS want it, to one decimal and never in the
  exponent form that Elixir gives a float of 1,000 or more.
  """
  def num(n), do: :erlang.float_to_binary(n * 1.0, decimals: 1)
end
