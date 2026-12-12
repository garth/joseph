defmodule JosephWeb.WidgetChart do
  @moduledoc """
  The geometry of a widget's chart or sparkline, worked out on the server
  from the points (`JosephWeb.WidgetComponents` draws it).

  The plot is an SVG whose view box is 1,000 units each way and is
  stretched to the box it sits in (`preserveAspectRatio="none"`), with
  strokes that do not stretch. So everything here is a position from 0 to
  1,000, and a label outside the SVG is placed at the same position as a
  percentage, which keeps text the size of the page's text at any width.

  A `window` keeps the points from that long before `now`. For a line, the
  last point before the window is kept too, and the SVG clips it at the
  edge, so the line runs to the edge as the data does. Bars are placed in
  slots, one for each time any series has a point.
  """

  alias Joseph.Widgets.Spec

  @size 1000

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
  at each point, left out above `Spec.max_marker_points/0` points). `opts`: `:kind` (`"line"` or `"bar"`),
  `:window` (seconds or nil), `:now`, `:y_min`, `:y_max` and `:refs`
  (numbers).
  """
  def build(series, opts) do
    now = Keyword.fetch!(opts, :now)
    kind = Keyword.get(opts, :kind, "line")
    start = opts[:window] && DateTime.add(now, -opts[:window])

    shown = Enum.map(series, &Map.put(&1, :points, visible(&1.points, start, kind)))
    inside = Enum.flat_map(shown, fn s -> Enum.filter(s.points, &after?(&1, start)) end)

    if inside == [] do
      %__MODULE__{}
    else
      refs = Keyword.get(opts, :refs, [])

      {y0, y1, ticks} =
        y_range(Enum.map(inside, &elem(&1, 1)) ++ refs, kind, opts[:y_min], opts[:y_max])

      y = fn v -> @size - (v - y0) / (y1 - y0) * @size end

      chart =
        case kind do
          "bar" -> bars(shown, y, y0)
          _line -> lines(shown, x_range(inside, start, now), y)
        end

      %{
        chart
        | refs: Enum.map(refs, &round1(y.(&1))),
          y_ticks: Enum.map(ticks, &{round1(y.(&1)), &1}),
          empty: false
      }
    end
  end

  defp after?(_point, nil), do: true
  defp after?({at, _v}, start), do: DateTime.compare(at, start) != :lt

  defp visible(points, nil, _kind), do: points

  defp visible(points, start, kind) do
    {before, inside} = Enum.split_while(points, &(not after?(&1, start)))

    case {kind, List.last(before)} do
      {"line", nil} -> inside
      {"line", last} -> [last | inside]
      _bar -> inside
    end
  end

  defp x_range(points, start, now) do
    times = Enum.map(points, fn {at, _} -> DateTime.to_unix(at) end)
    x0 = if start, do: DateTime.to_unix(start), else: Enum.min(times)
    x1 = Enum.max([Enum.max(times) | if(start, do: [DateTime.to_unix(now)], else: [])])
    if x1 == x0, do: {x0 - 43_200, x1 + 43_200}, else: {x0, x1}
  end

  # The range shown on the y axis and the values to label on it. The range
  # runs from a round number below the values to one above, in steps of 1,
  # 2, 2.5 or 5 times a power of ten, from zero for bars, so that the
  # labels are round too. An end the spec gives is kept as it is.
  defp y_range(values, kind, given_min, given_max) do
    {lo, hi} = Enum.min_max(values)
    lo = if kind == "bar", do: min(lo, 0), else: lo

    {lo, hi} =
      if hi == lo, do: {lo - max(abs(lo) * 0.1, 1), hi + max(abs(hi) * 0.1, 1)}, else: {lo, hi}

    step = nice((hi - lo) / 4)
    lo = given_min || Float.floor(lo / step) * step
    hi = given_max || Float.ceil(hi / step) * step
    {lo, hi} = if hi > lo, do: {lo, hi}, else: {lo, lo + 1}

    ticks =
      if given_min || given_max,
        do: [hi, (lo + hi) / 2, lo],
        else: hi |> Stream.iterate(&(&1 - step)) |> Enum.take_while(&(&1 >= lo - step / 1000))

    {lo, hi, Enum.map(ticks, &tidy_number/1)}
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

  defp lines(series, {x0, x1}, y) do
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

        %{index: s.index, line: s.line, d: path, dots: dots(s, x, y)}
      end

    ticks =
      [x0, div(x0 + x1, 2), x1]
      |> Enum.map(&DateTime.from_unix!/1)
      |> Enum.zip([0, 500, @size])
      |> Enum.map(fn {at, pos} -> {pos, at} end)

    %__MODULE__{lines: lines, x_ticks: ticks}
  end

  # One zero-length subpath for each point; the SVG draws each as a round
  # dot with a stroke that does not stretch, so it stays a circle in a
  # stretched plot.
  defp dots(%{points: points} = s, x, y) do
    if Map.get(s, :markers, false) and length(points) <= Spec.max_marker_points() do
      Enum.map_join(points, " ", fn {at, v} -> "M#{num(x.(at))} #{num(y.(v))} l0.01 0" end)
    end
  end

  defp bars(series, y, y0) do
    times =
      series
      |> Enum.flat_map(fn s -> Enum.map(s.points, fn {at, _} -> DateTime.to_unix(at) end) end)
      |> Enum.uniq()
      |> Enum.sort()

    slots = length(times)
    slot = @size / slots
    groups = max(length(series), 1)
    width = slot * 0.72 / groups
    base = y.(max(y0, 0))

    bars =
      for {s, g} <- Enum.with_index(series),
          {at, v} <- s.points do
        i = Enum.find_index(times, &(&1 == DateTime.to_unix(at)))
        left = i * slot + slot * 0.14 + g * width
        top = y.(v)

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
    shown = visible(points, start, "line")
    inside = Enum.filter(shown, &after?(&1, start))

    if inside == [] do
      nil
    else
      values = Enum.map(inside, &elem(&1, 1)) ++ List.wrap(target)
      {lo, hi} = Enum.min_max(values)
      pad = if hi == lo, do: max(abs(hi) * 0.1, 1), else: (hi - lo) * 0.1
      {y0, y1} = {lo - pad, hi + pad}
      y = fn v -> @size - (v - y0) / (y1 - y0) * @size end

      %{lines: [%{d: d}]} =
        lines([%{points: shown, index: 1, line: "solid"}], x_range(inside, start, now), y)

      %{d: d, target: target && round1(y.(target))}
    end
  end

  defp round1(n), do: Float.round(n * 1.0, 1)

  @doc """
  A position as SVG and CSS want it, to one decimal and never in the
  exponent form that Elixir gives a float of 1,000 or more.
  """
  def num(n), do: :erlang.float_to_binary(n * 1.0, decimals: 1)
end
