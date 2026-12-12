defmodule JosephWeb.WidgetComponents do
  @moduledoc """
  Draws widgets (`Joseph.Widgets`): a card for each, and a component for
  each node type in `Joseph.Widgets.Spec`.

  A spec reaches this module only after the checks, so every key in it is
  one the table allows. Everything an agent wrote is text: HEEx escapes it,
  Markdown goes through `JosephWeb.Markdown`, icons come from the spec's
  allowlist, and colours come from tones, which map to the app's own
  status colours. Each tone also has an icon and words, so that nothing is
  told by colour alone.
  """

  use JosephWeb, :html

  import JosephWeb.JosephComponents, only: [duration_label: 1, elapsed: 1]

  alias Joseph.Schedules.Zone
  alias Joseph.Widgets.{Spec, Widget}
  alias JosephWeb.WidgetChart

  @doc "A widget's card."
  attr :widget, Widget, required: true
  attr :now, :any, required: true
  attr :fresh, :boolean, default: false, doc: "changed since the user last looked"

  attr :zone, :string,
    default: "Etc/UTC",
    doc: "the zone for dates on charts, unless the spec has tz"

  def card(%{widget: %Widget{spec: nil}} = assigns) do
    ~H"""
    <article
      id={"widget-#{@widget.id}"}
      class="widget-card glass-solid"
      data-size="full"
      aria-labelledby={"widget-#{@widget.id}-title"}
    >
      <header class="flex items-center gap-2">
        <.icon name="hero-exclamation-triangle" class="size-5 shrink-0 text-[var(--glass-warning)]" />
        <h3 id={"widget-#{@widget.id}-title"} class="min-w-0 flex-1 truncate font-semibold">
          {@widget.id}
        </h3>
      </header>
      <p class="mt-2 text-sm text-ink-muted">
        This widget's files do not pass the checks, so it cannot be shown. Ask Joseph to fix it.
      </p>
      <ul id={"widget-#{@widget.id}-problems"} class="mt-2 space-y-1 text-xs text-ink-muted">
        <li :for={p <- @widget.problems}>
          <code class="font-mono">{if p.path == "", do: "/", else: p.path}</code>: {p.message}
        </li>
      </ul>
    </article>
    """
  end

  def card(assigns) do
    widget = assigns.widget
    stale? = Widget.stale?(widget, assigns.now)

    assigns =
      assign(assigns,
        spec: widget.spec,
        stale: stale?,
        stale_text: stale? && stale_text(widget, assigns.now),
        base: "widget-#{widget.id}",
        data: %{
          values: widget.values,
          series: widget.series,
          declared: widget.spec["data"]["series"],
          now: assigns.now,
          zone: widget.spec["tz"] || assigns.zone
        }
      )

    ~H"""
    <article
      id={@base}
      class={["widget-card glass-solid", @stale && "widget-stale"]}
      data-size={@spec["size"]}
      data-stale={@stale && "true"}
      aria-labelledby={"#{@base}-title"}
    >
      <header class="flex items-start gap-2.5">
        <span
          :if={@spec["icon"]}
          class="grid size-8 shrink-0 place-items-center rounded-lg bg-fill"
          aria-hidden="true"
        >
          <.icon name={@spec["icon"]} class="size-4.5" />
        </span>
        <div class="min-w-0 flex-1">
          <h3 id={"#{@base}-title"} class="truncate font-semibold leading-8">{@spec["title"]}</h3>
          <p :if={@spec["description"]} class="text-xs text-ink-muted">{@spec["description"]}</p>
        </div>
        <span
          :if={@fresh}
          id={"#{@base}-fresh"}
          class="glass-chip mt-1 shrink-0"
          data-tone="accent"
        >
          <.icon name="hero-sparkles-mini" class="size-3.5" /> Changed
        </span>
      </header>

      <p
        :if={@widget.error}
        id={"#{@base}-error"}
        class="mt-3 flex items-start gap-1.5 text-sm text-[var(--glass-warning)]"
      >
        <.icon name="hero-exclamation-triangle-mini" class="mt-0.5 size-4 shrink-0" />
        <span>{@widget.error}</span>
      </p>

      <div class="mt-3">
        <.widget_node node={@spec["body"]} data={@data} id={"#{@base}-body"} />
      </div>

      <footer id={"#{@base}-footer"} class="mt-3 flex items-center gap-1.5 text-xs text-ink-muted">
        <span
          :if={@stale}
          id={"#{@base}-stale"}
          class="inline-flex items-center gap-1 font-semibold text-[var(--glass-warning)]"
          title={@stale_text}
        >
          <.icon name="hero-clock-mini" class="size-3.5" />
          Stale<span class="sr-only">: {@stale_text}</span>.
        </span>
        <%= if @widget.updated_at do %>
          <span>
            Updated <.elapsed id={"#{@base}-age"} from={@widget.updated_at} /> ago{by(@widget)}
          </span>
        <% else %>
          <span>No data yet</span>
        <% end %>
      </footer>
    </article>
    """
  end

  defp by(%Widget{updated_by: nil}), do: ""
  defp by(%Widget{updated_by: who}), do: " by " <> who

  defp stale_text(widget, now) do
    every = widget.spec["stale_after"] |> Spec.seconds() |> duration_label()
    ago = duration_label(DateTime.diff(now, widget.updated_at))
    "expected every #{every}; last update #{ago} ago"
  end

  # Nodes ------------------------------------------------------------------

  attr :node, :map, required: true
  attr :data, :map, required: true, doc: "values, series, declared, now and zone"
  attr :id, :string, required: true

  def widget_node(%{node: %{"type" => type}} = assigns) when type in ["stack", "row"] do
    assigns =
      assign(assigns,
        gap: gap(assigns.node["gap"]),
        children: Enum.with_index(assigns.node["children"] || [])
      )

    ~H"""
    <div
      id={@id}
      class={[
        "flex",
        @gap,
        if(@node["type"] == "stack",
          do: "flex-col",
          else: ["flex-wrap", align(@node["align"]), "[&>*]:min-w-[8rem] [&>*]:flex-1"]
        )
      ]}
    >
      <.widget_node :for={{child, i} <- @children} node={child} data={@data} id={"#{@id}-#{i}"} />
    </div>
    """
  end

  def widget_node(%{node: %{"type" => "markdown"}} = assigns) do
    assigns = assign(assigns, :text, resolve(assigns.node["text"], assigns.data))

    ~H"""
    <div id={@id} class="markdown widget-markdown break-words text-sm">
      {if is_binary(@text), do: JosephWeb.Markdown.to_html(@text), else: "–"}
    </div>
    """
  end

  def widget_node(%{node: %{"type" => "stat"} = node} = assigns) do
    value = resolve(node["value"], assigns.data)
    delta = resolve(node["delta"], assigns.data)

    assigns =
      assign(assigns,
        text: format(value, node),
        delta: is_number(delta) && delta,
        delta_text: is_number(delta) && format(abs(delta), node),
        delta_tone: delta_tone(delta, node["good"])
      )

    ~H"""
    <div id={@id} class="min-w-0">
      <p :if={@node["label"]} class="widget-label">{@node["label"]}</p>
      <p class="flex flex-wrap items-baseline gap-x-2">
        <span class="text-2xl font-semibold tabular-nums">{@text}</span>
        <span
          :if={@delta}
          id={"#{@id}-delta"}
          class="widget-tone inline-flex items-center gap-0.5 text-sm font-semibold tabular-nums"
          data-tone={@delta_tone}
        >
          <.icon
            name={
              cond do
                @delta > 0 -> "hero-arrow-up-mini"
                @delta < 0 -> "hero-arrow-down-mini"
                true -> "hero-minus-mini"
              end
            }
            class="size-4"
          />
          <span class="sr-only">{direction(@delta)}</span>{@delta_text}
        </span>
      </p>
    </div>
    """
  end

  def widget_node(%{node: %{"type" => "progress"} = node} = assigns) do
    value = resolve(node["value"], assigns.data)
    max = resolve(node["max"], assigns.data)
    measurable? = is_number(value) and is_number(max) and max > 0
    words = if measurable?, do: progress_words(value, max, node), else: "No figure yet"

    assigns =
      assign(assigns,
        measurable: measurable?,
        width: if(measurable?, do: (value / max * 100) |> min(100) |> max(0) |> Float.round(1)),
        tone: measurable? && progress_tone(value / max, node),
        words: words,
        value: value,
        max: max
      )

    ~H"""
    <div id={@id} class="min-w-0">
      <div class="flex items-baseline justify-between gap-3">
        <span :if={@node["label"]} id={"#{@id}-label"} class="widget-label">{@node["label"]}</span>
        <span id={"#{@id}-figure"} class="ml-auto text-sm font-semibold tabular-nums">{@words}</span>
      </div>
      <div
        class="widget-bar mt-1.5"
        data-tone={@tone}
        role="meter"
        aria-labelledby={@node["label"] && "#{@id}-label"}
        aria-label={!@node["label"] && "Progress"}
        aria-valuemin="0"
        aria-valuemax={@measurable && @max}
        aria-valuenow={@measurable && Kernel.min(@value, @max)}
        aria-valuetext={@words}
      >
        <i :if={@measurable} style={"width: #{@width}%"}></i>
      </div>
    </div>
    """
  end

  def widget_node(%{node: %{"type" => "status"} = node} = assigns) do
    value = resolve(node["value"], assigns.data)
    tone = (node["tones"] || %{})[status_key(value)] || "unknown"

    assigns = assign(assigns, text: status_text(value), tone: tone)

    ~H"""
    <div id={@id} class="flex min-w-0 flex-wrap items-center gap-2">
      <span :if={@node["label"]} class="widget-label">{@node["label"]}</span>
      <span id={"#{@id}-chip"} class="glass-chip" data-tone={chip_tone(@tone)} data-state={@tone}>
        <.icon name={tone_icon(@tone)} class="size-4" />
        <span class="sr-only">{tone_word(@tone)}:</span>
        {@text}
      </span>
    </div>
    """
  end

  def widget_node(%{node: %{"type" => "timestamp"} = node} = assigns) do
    value = resolve(node["value"], assigns.data)

    at =
      case is_binary(value) && DateTime.from_iso8601(value) do
        {:ok, at, _offset} -> at
        _ -> nil
      end

    assigns = assign(assigns, at: at, style: node["style"] || "relative")

    ~H"""
    <div id={@id} class="min-w-0">
      <p :if={@node["label"]} class="widget-label">{@node["label"]}</p>
      <p class="text-lg font-semibold tabular-nums">
        <%= cond do %>
          <% is_nil(@at) -> %>
            –
          <% @style == "absolute" -> %>
            <time
              id={"#{@id}-time"}
              phx-hook="LocalTime"
              datetime={DateTime.to_iso8601(@at)}
              data-full
            >
              {Calendar.strftime(@at, "%-d %b %Y %H:%M")} UTC
            </time>
          <% true -> %>
            <time
              id={"#{@id}-time"}
              phx-hook="WidgetTime"
              datetime={DateTime.to_iso8601(@at)}
              data-style={@style}
            >
              {relative(@at, @style)}
            </time>
        <% end %>
      </p>
    </div>
    """
  end

  def widget_node(%{node: %{"type" => "sparkline"} = node} = assigns) do
    data = assigns.data
    name = node["series"]["$series"]
    points = data.series[name] || []
    target = resolve(node["target"], data)
    line = WidgetChart.sparkline(points, Spec.seconds(node["window"]), data.now, target)
    unit_node = Map.put_new(node, "unit", data.declared[name]["unit"])
    last = resolve(node["series"], data)
    label = node["label"] || data.declared[name]["label"] || name

    assigns =
      assign(assigns,
        line: line,
        last: last && format(last, unit_node),
        summary:
          spark_summary(label, node["window"], last && format(last, unit_node), target, unit_node)
      )

    ~H"""
    <div id={@id} class="flex min-w-0 items-center gap-3">
      <div class="min-w-0 flex-1">
        <p :if={@node["label"]} class="widget-label">{@node["label"]}</p>
        <div class="widget-spark" role="img" aria-label={@summary}>
          <svg
            :if={@line}
            viewBox="0 0 1000 1000"
            preserveAspectRatio="none"
            aria-hidden="true"
            focusable="false"
          >
            <line
              :if={@line.target}
              x1="0"
              x2="1000"
              y1={WidgetChart.num(@line.target)}
              y2={WidgetChart.num(@line.target)}
              class="widget-chart-ref"
              vector-effect="non-scaling-stroke"
            />
            <path
              d={@line.d}
              class="widget-chart-line"
              data-series="1"
              vector-effect="non-scaling-stroke"
            />
          </svg>
          <span :if={!@line} class="text-xs text-ink-muted">No points yet</span>
        </div>
      </div>
      <span :if={@node["show_last"] && @last} class="shrink-0 text-sm font-semibold tabular-nums">
        {@last}
      </span>
    </div>
    """
  end

  def widget_node(%{node: %{"type" => "chart"} = node} = assigns) do
    data = assigns.data
    axis = node["y"] || %{}

    series =
      node["series"]
      |> Enum.with_index(1)
      |> Enum.map(fn {item, i} ->
        name = item["series"]

        %{
          name: name,
          index: i,
          line: item["line"] || "solid",
          markers: item["points"] == true,
          label: item["label"] || data.declared[name]["label"] || name,
          unit: data.declared[name]["unit"],
          points: data.series[name] || []
        }
      end)

    refs =
      for ref <- node["reference"] || [],
          value = resolve(ref["value"], data),
          is_number(value),
          do: %{value: value, label: ref["label"]}

    chart =
      WidgetChart.build(series,
        kind: node["kind"] || "line",
        window: Spec.seconds(node["window"]),
        now: data.now,
        y_min: number_or_nil(resolve(axis["min"], data)),
        y_max: number_or_nil(resolve(axis["max"], data)),
        refs: Enum.map(refs, & &1.value)
      )

    unit_node = Map.put_new(node, "unit", axis["unit"] || hd(series).unit)

    assigns =
      assign(assigns,
        chart: chart,
        series: series,
        refs: Enum.zip(refs, chart.refs),
        unit_node: unit_node,
        summary: chart_summary(node, series, unit_node, data),
        zone: data.zone,
        dashed: Enum.any?(series, &(&1.line == "dashed"))
      )

    ~H"""
    <figure id={@id} class="widget-chart min-w-0">
      <figcaption :if={@node["label"]} class="widget-label">{@node["label"]}</figcaption>
      <p :if={@chart.empty} class="py-6 text-center text-sm text-ink-muted">No points yet</p>
      <div :if={!@chart.empty} class="widget-chart-frame" role="img" aria-label={@summary}>
        <div class="widget-chart-y" aria-hidden="true">
          <span :for={{pos, v} <- @chart.y_ticks} style={"top: #{WidgetChart.num(pos / 10)}%"}>
            {format(v, Map.delete(@unit_node, "unit"))}
          </span>
        </div>
        <div class="widget-chart-plot">
          <svg viewBox="0 0 1000 1000" preserveAspectRatio="none" aria-hidden="true" focusable="false">
            <line
              :for={{pos, _v} <- @chart.y_ticks}
              x1="0"
              x2="1000"
              y1={WidgetChart.num(pos)}
              y2={WidgetChart.num(pos)}
              class="widget-chart-grid"
              vector-effect="non-scaling-stroke"
            />
            <rect
              :for={bar <- @chart.bars}
              x={WidgetChart.num(bar.x)}
              y={WidgetChart.num(bar.y)}
              width={WidgetChart.num(bar.width)}
              height={WidgetChart.num(bar.height)}
              class="widget-chart-bar"
              data-series={bar.index}
            />
            <path
              :for={line <- @chart.lines}
              d={line.d}
              class="widget-chart-line"
              data-series={line.index}
              data-line={line.line}
              vector-effect="non-scaling-stroke"
            />
            <path
              :for={line <- @chart.lines}
              :if={line.dots}
              d={line.dots}
              class="widget-chart-dots"
              data-series={line.index}
              vector-effect="non-scaling-stroke"
            />
            <line
              :for={{_ref, pos} <- @refs}
              x1="0"
              x2="1000"
              y1={WidgetChart.num(pos)}
              y2={WidgetChart.num(pos)}
              class="widget-chart-ref"
              vector-effect="non-scaling-stroke"
            />
          </svg>
          <span
            :for={{ref, pos} <- @refs}
            :if={ref.label}
            class="widget-chart-ref-label"
            style={"top: #{WidgetChart.num(pos / 10)}%"}
            aria-hidden="true"
          >
            {ref.label}
          </span>
        </div>
        <div class="widget-chart-x" aria-hidden="true">
          <span :for={{pos, at} <- @chart.x_ticks} style={"left: #{WidgetChart.num(pos / 10)}%"}>
            {day(at, @zone)}
          </span>
        </div>
      </div>
      <ul
        :if={!@chart.empty and (length(@series) > 1 or @dashed)}
        class="widget-legend"
        aria-hidden="true"
      >
        <li :for={s <- @series} data-series={s.index} data-line={s.line}>
          <i></i><span>{s.label}</span>
        </li>
      </ul>
      <%!-- The wrapper is the one that is clipped to a pixel. A table is not
           clipped by overflow, so with sr-only on the table itself its rows
           took their full height over the card's footer and made the
           scrolling area thousands of pixels too long. --%>
      <div :if={!@chart.empty} class="sr-only">
        <table>
          <caption>{@node["label"] || "Chart"}, the points</caption>
          <thead>
            <tr>
              <th scope="col">Series</th><th scope="col">Time</th><th scope="col">Value</th>
            </tr>
          </thead>
          <tbody>
            <%= for s <- @series, {at, v} <- Enum.take(s.points, -100) do %>
              <tr>
                <td>{s.label}</td>
                <td>{day(at, @zone, :full)}</td>
                <td>{format(v, Map.put(@unit_node, "unit", s.unit || @unit_node["unit"]))}</td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    </figure>
    """
  end

  defp number_or_nil(n) when is_number(n), do: n
  defp number_or_nil(_n), do: nil

  # What a screen reader hears for a chart: each series, over its window,
  # from its first figure to its last.
  defp chart_summary(node, series, unit_node, data) do
    window = node["window"] && " over #{window_words(node["window"])}"

    parts =
      for s <- series do
        node_for = Map.put(unit_node, "unit", s.unit || unit_node["unit"])
        window = Spec.seconds(node["window"])

        # The points the chart shows: those in the window, with the one
        # before it for a line, which runs in from the edge.
        points =
          if window do
            start = DateTime.add(data.now, -window)

            {before, inside} =
              Enum.split_while(s.points, &(DateTime.compare(elem(&1, 0), start) == :lt))

            if node["kind"] == "bar" or before == [],
              do: inside,
              else: [List.last(before) | inside]
          else
            s.points
          end

        case points do
          [] ->
            "#{s.label}: no points"

          [{_, v}] ->
            "#{s.label}: #{format(v, node_for)}"

          [{_, a} | _] ->
            "#{s.label}: from #{format(a, node_for)} to #{format(elem(List.last(points), 1), node_for)}"
        end
      end

    "#{node["label"] || "Chart"}#{window}. " <> Enum.join(parts, "; ") <> "."
  end

  defp spark_summary(label, window, last, target, node) do
    [
      label,
      window && "over #{window_words(window)}",
      last && "latest #{last}",
      target && "target #{format(target, node)}"
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join(", ")
  end

  defp window_words(window) do
    case Regex.run(~r/\A(\d+)([smhdw])\z/, window) do
      [_, "1", unit] -> "1 #{unit_word(unit)}"
      [_, n, unit] -> "#{n} #{unit_word(unit)}s"
      _ -> window
    end
  end

  defp unit_word("s"), do: "second"
  defp unit_word("m"), do: "minute"
  defp unit_word("h"), do: "hour"
  defp unit_word("d"), do: "day"
  defp unit_word("w"), do: "week"

  # A date on a chart's axis, in the widget's zone.
  defp day(at, zone, style \\ :short) do
    local = Zone.local(at, zone)

    case style do
      :short -> Calendar.strftime(local, "%-d %b")
      :full -> Calendar.strftime(local, "%-d %b %Y %H:%M")
    end
  rescue
    _ -> Calendar.strftime(at, "%-d %b")
  end

  # Values -----------------------------------------------------------------

  defp resolve(%{"$value" => name}, data), do: data.values[name]

  defp resolve(%{"$series" => name}, data) do
    case List.last(data.series[name] || []) do
      {_at, v} -> v
      nil -> nil
    end
  end

  # The change in a series since its point nearest `over` before its last.
  defp resolve(%{"series" => name, "over" => over}, data) do
    points = data.series[name] || []

    with {last_at, last} <- List.last(points),
         seconds when is_integer(seconds) <- Spec.seconds(over),
         then = DateTime.add(last_at, -seconds),
         {at, v} when at != last_at <-
           Enum.min_by(points, fn {at, _} -> abs(DateTime.diff(at, then)) end) do
      last - v
    else
      _ -> nil
    end
  end

  defp resolve(literal, _data), do: literal

  @doc """
  A value as the node's `format` writes it, with its unit, in British
  English: `1,840 kcal`, `42%`, `1 h 20 min`, `£12.50`.
  """
  def format(nil, _node), do: "–"
  def format(value, _node) when is_binary(value), do: value

  def format(value, node) when is_number(value) do
    decimals = node["decimals"]

    case node["format"] do
      "integer" ->
        value |> round() |> group() |> unit(node)

      "percent" ->
        number(value * 100, decimals || 0) <> "%"

      "duration" ->
        duration_label(round(value))

      "bytes" ->
        bytes(value)

      "currency" ->
        currency(node["currency"]) <> number(value, decimals || 2)

      _number ->
        value |> number(decimals) |> unit(node)
    end
  end

  defp unit(text, %{"unit" => unit}) when is_binary(unit), do: text <> " " <> unit
  defp unit(text, _node), do: text

  # A number with its thousands grouped, to `decimals` places, or as few
  # as it needs up to two.
  defp number(value, nil) when is_integer(value), do: group(value)

  defp number(value, nil) do
    text = :erlang.float_to_binary(value * 1.0, decimals: 2)
    text = text |> String.trim_trailing("0") |> String.trim_trailing(".")
    regroup(text)
  end

  defp number(value, 0), do: value |> round() |> group()

  defp number(value, decimals),
    do: regroup(:erlang.float_to_binary(value * 1.0, decimals: decimals))

  defp regroup(text) do
    case String.split(text, ".") do
      [whole] -> group(String.to_integer(whole))
      [whole, part] -> group(String.to_integer(whole)) <> "." <> part
    end
  end

  defp group(n) when n < 0, do: "-" <> group(-n)

  defp group(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp bytes(value) do
    {n, unit} =
      Enum.reduce_while(["B", "KB", "MB", "GB", "TB"], {value * 1.0, "B"}, fn unit, {n, _} ->
        if abs(n) < 1024 or unit == "TB", do: {:halt, {n, unit}}, else: {:cont, {n / 1024, unit}}
      end)

    if unit == "B", do: "#{round(n)} B", else: number(n, 1) <> " " <> unit
  end

  defp currency("GBP"), do: "£"
  defp currency("EUR"), do: "€"
  defp currency("USD"), do: "$"
  defp currency(nil), do: ""
  defp currency(code), do: code <> " "

  defp progress_words(value, max, node) do
    case node["show"] do
      "percent" ->
        number(value / max * 100, 0) <> "%"

      "remaining" when value > max ->
        format(value - max, node) <> " over"

      "remaining" ->
        format(max - value, node) <> " left"

      _value ->
        plain = Map.delete(node, "unit")
        format(value, plain) <> " of " <> format(max, node)
    end
  end

  # Past max, the tone `over` asks for; otherwise the highest threshold
  # reached.
  defp progress_tone(fraction, node) do
    if fraction > 1 and node["over"] do
      node["over"]
    else
      (node["thresholds"] || [])
      |> Enum.filter(&(fraction >= &1["at"]))
      |> Enum.max_by(& &1["at"], fn -> nil end)
      |> case do
        nil -> nil
        threshold -> threshold["tone"]
      end
    end
  end

  defp delta_tone(delta, good) when is_number(delta) and delta != 0 and good in ["up", "down"] do
    if delta > 0 == (good == "up"), do: "ok", else: "bad"
  end

  defp delta_tone(_delta, _good), do: "neutral"

  defp direction(delta) when delta > 0, do: "up "
  defp direction(delta) when delta < 0, do: "down "
  defp direction(_delta), do: "no change "

  defp status_key(true), do: "true"
  defp status_key(false), do: "false"
  defp status_key(value), do: value

  defp status_text(nil), do: "No value yet"
  defp status_text(true), do: "Yes"
  defp status_text(false), do: "No"
  defp status_text(value), do: value

  defp chip_tone("ok"), do: "success"
  defp chip_tone("warn"), do: "warning"
  defp chip_tone("bad"), do: "danger"
  defp chip_tone("info"), do: "info"
  defp chip_tone(_tone), do: nil

  defp tone_icon("ok"), do: "hero-check-circle-mini"
  defp tone_icon("warn"), do: "hero-exclamation-triangle-mini"
  defp tone_icon("bad"), do: "hero-x-circle-mini"
  defp tone_icon("info"), do: "hero-information-circle-mini"
  defp tone_icon("neutral"), do: "hero-minus-circle-mini"
  defp tone_icon(_tone), do: "hero-question-mark-circle-mini"

  defp tone_word("ok"), do: "Good"
  defp tone_word("warn"), do: "Warning"
  defp tone_word("bad"), do: "Problem"
  defp tone_word("info"), do: "Note"
  defp tone_word("neutral"), do: "Neutral"
  defp tone_word(_tone), do: "Unknown"

  @doc """
  An instant from now, as the `WidgetTime` hook writes it: `in 3 d 4 h`
  or `2 h 05 min ago`, or for a countdown `3 d 4 h to go` and `Reached`.
  """
  def relative(at, style, now \\ DateTime.utc_now()) do
    seconds = DateTime.diff(at, now)

    cond do
      style == "countdown" and seconds <= 0 -> "Reached"
      style == "countdown" -> duration_label(seconds) <> " to go"
      seconds >= 0 -> "in " <> duration_label(seconds)
      true -> duration_label(-seconds) <> " ago"
    end
  end

  defp gap("s"), do: "gap-2"
  defp gap("l"), do: "gap-5"
  defp gap(_m), do: "gap-3"

  defp align("start"), do: "items-start"
  defp align("end"), do: "items-end"
  defp align("centre"), do: "items-center"
  defp align(_none), do: "items-stretch"
end
