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
  alias Joseph.Widgets.{Bucket, Images, Spec, Widget}
  alias JosephWeb.WidgetChart

  @doc """
  The DOM id of a widget's card, from which the ids of everything in it
  are made by adding `-` and a name (`-title`, `-body-1-0`). A widget's id
  may hold `-` itself, so it is written here with `_` in its place, which
  an id cannot hold: two widgets can then never give the same id, as
  `fitness` with `-title` and `fitness-title` would.
  """
  def dom_id(id) when is_binary(id), do: "widget-" <> String.replace(id, "-", "_")

  @doc "A widget's card."
  attr :widget, Widget, required: true
  attr :now, :any, required: true
  attr :fresh, :boolean, default: false, doc: "changed since the user last looked"

  attr :zone, :string,
    default: "Etc/UTC",
    doc: "the zone for dates on charts, unless the spec has tz"

  attr :arranging, :boolean,
    default: false,
    doc: "in the overlay's Arrange mode: the card can take the focus and be dragged"

  slot :actions, doc: "buttons at the end of the card's header"
  slot :tools, doc: "the Arrange mode's buttons, under the header"

  def card(%{widget: %Widget{spec: nil}} = assigns) do
    ~H"""
    <article
      id={dom_id(@widget.id)}
      class="widget-card glass-solid"
      data-size={Widget.width(@widget)}
      data-widget={@widget.id}
      tabindex={@arranging && "-1"}
      aria-labelledby={"#{dom_id(@widget.id)}-title"}
    >
      <header class="flex items-center gap-2">
        <.icon name="hero-exclamation-triangle" class="size-5 shrink-0 text-[var(--glass-warning)]" />
        <h3 id={"#{dom_id(@widget.id)}-title"} class="min-w-0 flex-1 truncate font-semibold">
          {@widget.id}
        </h3>
        {render_slot(@actions)}
      </header>
      {render_slot(@tools)}
      <p class="mt-2 text-sm text-ink-muted">
        This widget's files do not pass the checks, so it cannot be shown. Ask Joseph to fix it.
      </p>
      <ul id={"#{dom_id(@widget.id)}-problems"} class="mt-2 space-y-1 text-xs text-ink-muted">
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
        base: dom_id(widget.id),
        data: %{
          widget: widget.id,
          images: widget.images,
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
      data-size={Widget.width(@widget)}
      data-widget={@widget.id}
      data-stale={@stale && "true"}
      tabindex={@arranging && "-1"}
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
        {render_slot(@actions)}
      </header>
      {render_slot(@tools)}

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
            Updated <.elapsed id={"#{@base}-age"} from={@widget.updated_at} /> ago
          </span>
        <% else %>
          <span>No data yet</span>
        <% end %>
      </footer>
    </article>
    """
  end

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
    # `show: "amount"` shows the value alone; the meter still says the max.
    spoken =
      if measurable? and node["show"] == "amount",
        do: progress_words(value, max, Map.delete(node, "show")),
        else: words

    bar = if measurable?, do: progress_bar(value, max, node, assigns.data)

    assigns =
      assign(assigns,
        measurable: measurable?,
        bar: bar,
        detailed: Map.has_key?(node, "marks") or Map.has_key?(node, "segments"),
        tone: measurable? && !node["segments"] && progress_tone(value / max, node),
        words: words,
        text: if(bar, do: Enum.join([spoken | bar.summary], "; "), else: spoken),
        value: value,
        max: max
      )

    if node["style"] in ["ring", "gauge"],
      do: progress_dial(assigns),
      else: progress_line(assigns)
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

  def widget_node(%{node: %{"type" => "image"} = node} = assigns) do
    data = assigns.data
    name = resolve(node["source"], data)
    meta = is_binary(name) && Images.name?(name) && (data[:images] || %{})[name]
    decorative? = node["decorative"] == true
    caption = line_or_nil(resolve(node["caption"], data))

    alt =
      cond do
        decorative? -> ""
        text = line_or_nil(resolve(node["alt"], data)) -> text
        caption -> caption
        true -> "Image"
      end

    assigns =
      assign(assigns,
        meta: meta || nil,
        src:
          meta &&
            ~p"/widgets/#{data.widget}/images/#{name}?#{[v: Images.version(meta)]}",
        alt: alt,
        caption: caption,
        decorative: decorative?,
        fit: node["fit"] || "contain",
        frame: image_frame(node, meta)
      )

    ~H"""
    <figure id={@id} class="widget-image min-w-0" data-fit={@fit}>
      <div
        id={"#{@id}-frame"}
        class={["widget-image-frame", @frame.class]}
        style={@frame.style}
      >
        <%= if @meta do %>
          <img
            id={"#{@id}-img"}
            src={@src}
            alt={@alt}
            width={@meta["width"]}
            height={@meta["height"]}
            loading="lazy"
            decoding="async"
            draggable="false"
          />
        <% else %>
          <span
            id={"#{@id}-missing"}
            class="widget-image-missing"
            role={if(@decorative, do: nil, else: "img")}
            aria-label={if(@decorative, do: nil, else: "No image yet: " <> @alt)}
            aria-hidden={@decorative && "true"}
          >
            <.icon name="hero-photo" class="size-6" />
            <span aria-hidden="true">No image yet</span>
          </span>
        <% end %>
      </div>
      <figcaption :if={@caption} id={"#{@id}-caption"} class="widget-image-caption">
        {@caption}
      </figcaption>
    </figure>
    """
  end

  def widget_node(%{node: %{"type" => "sparkline"} = node} = assigns) do
    data = assigns.data
    name = node["series"]["$series"]
    {points, _slots} = bucketed(data.series[name] || [], node, data)
    target = resolve(node["target"], data)
    line = WidgetChart.sparkline(points, Spec.seconds(node["window"]), data.now, target)
    unit_node = Map.put_new(node, "unit", data.declared[name]["unit"])

    last =
      if node["bucket"],
        do: points |> List.last() |> then(&(&1 && elem(&1, 1))),
        else: resolve(node["series"], data)

    label = node["label"] || data.declared[name]["label"] || name

    assigns =
      assign(assigns,
        line: line,
        last: last && format(last, unit_node),
        summary:
          spark_summary(
            label,
            node["window"],
            node["bucket"],
            last && format(last, unit_node),
            target,
            unit_node
          )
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

  # A bar for each item of a list. Each item is a list item with its label
  # and figure as text, so a screen reader reads the bars as a list; the
  # tracks are drawn beside them and hidden from it, and the scale and the
  # references are said once in words.
  # Every view is drawn, the default shown and the rest hidden; the
  # WidgetTabs hook (assets/js/widget_tabs.js) switches between them in the
  # browser, remembers the choice on the device, and shows it again after
  # a patch puts back what is drawn here. Without the hook the default
  # view is what shows.
  def widget_node(%{node: %{"type" => "tabs"} = node} = assigns) do
    tabs = Enum.with_index(node["tabs"] || [])
    default = node["default"] || 0
    widget = assigns.data[:widget]

    # The node's path in the card (body-0), which with the widget's own id
    # names the device's choice; the card's ids are `dom_id/1`'s.
    path =
      if widget,
        do: String.replace_prefix(assigns.id, dom_id(widget) <> "-", ""),
        else: assigns.id

    assigns =
      assign(assigns,
        tabs: tabs,
        default: if(default < length(tabs), do: default, else: 0),
        title: widget && dom_id(widget) <> "-title",
        store: "joseph:widget-tab:#{widget}:#{path}"
      )

    ~H"""
    <div
      id={@id}
      class="widget-tabs min-w-0"
      phx-hook="WidgetTabs"
      data-default={@default}
      data-store={@store}
    >
      <div
        id={"#{@id}-list"}
        role="tablist"
        class="widget-tabs-list"
        aria-label={@node["label"]}
        aria-labelledby={!@node["label"] && @title}
      >
        <button
          :for={{tab, i} <- @tabs}
          id={"#{@id}-tab-#{i}"}
          type="button"
          role="tab"
          class="widget-tab"
          aria-selected={to_string(i == @default)}
          aria-controls={"#{@id}-panel-#{i}"}
          tabindex={if(i == @default, do: "0", else: "-1")}
          data-label={tab["label"]}
        >
          {tab["label"]}
        </button>
      </div>
      <div
        :for={{tab, i} <- @tabs}
        id={"#{@id}-panel-#{i}"}
        role="tabpanel"
        class="widget-tabs-panel"
        aria-labelledby={"#{@id}-tab-#{i}"}
        tabindex="0"
        hidden={i != @default}
      >
        <.widget_node node={tab["body"]} data={@data} id={"#{@id}-#{i}"} />
      </div>
    </div>
    """
  end

  def widget_node(%{node: %{"type" => "bars"} = node} = assigns) do
    data = assigns.data
    items = resolve(node["items"], data)

    refs =
      for ref <- node["reference"] || [],
          value = resolve(ref["value"], data),
          is_number(value),
          do: %{value: value, label: ref["label"]}

    geometry =
      JosephWeb.WidgetBars.build(if(is_list(items), do: items, else: []),
        max: resolve(node["max"], data),
        refs: refs,
        tone: node["tone"]
      )

    figure = &format(&1, node)

    assigns =
      assign(assigns,
        orientation: node["orientation"] || "horizontal",
        bars: geometry.bars,
        refs: Enum.map(geometry.refs, &Map.put(&1, :figure, figure.(&1.value))),
        state:
          cond do
            not is_list(items) -> :none
            geometry.bars == [] -> :empty
            true -> :bars
          end,
        empty: bars_empty(resolve(node["empty"], data)),
        figure: figure,
        summary: bars_summary(geometry, node, figure)
      )

    ~H"""
    <figure id={@id} class="widget-bars min-w-0" data-orientation={@orientation}>
      <figcaption :if={@node["label"]} class="widget-label">{@node["label"]}</figcaption>
      <p :if={@state == :none} id={"#{@id}-none"} class="widget-bars-empty">No figures yet</p>
      <p :if={@state == :empty} id={"#{@id}-empty"} class="widget-bars-empty">
        <.icon name="hero-check-circle-mini" class="size-4 shrink-0" />
        <span>{@empty}</span>
      </p>
      <div :if={@state == :bars} id={"#{@id}-frame"} class="widget-bars-frame">
        <p class="sr-only">{@summary}</p>
        <div
          :if={@orientation == "horizontal" and Enum.any?(@refs, &(&1.shown and &1.label))}
          class="widget-bars-scale"
          aria-hidden="true"
        >
          <span
            :for={{ref, i} <- Enum.with_index(@refs)}
            :if={ref.shown and ref.label}
            id={"#{@id}-ref-#{i}"}
            class="widget-bars-ref-label"
            data-align={ref.align}
            style={"left: #{ref.at}%"}
          >
            {ref.label} <span class="widget-bars-ref-figure">{ref.figure}</span>
          </span>
        </div>
        <div :if={@orientation == "vertical"} class="widget-bars-refs" aria-hidden="true">
          <span
            :for={{ref, i} <- Enum.with_index(@refs)}
            :if={ref.shown}
            id={"#{@id}-ref-#{i}"}
            class="widget-bars-ref-line"
            style={"bottom: #{ref.at}%"}
          ></span>
        </div>
        <ul id={"#{@id}-list"} class="widget-bars-list" style={"--bars: #{length(@bars)}"}>
          <li
            :for={{bar, i} <- Enum.with_index(@bars)}
            id={"#{@id}-bar-#{i}"}
            class="widget-bars-item"
            data-tone={bar.tone}
          >
            <div class="widget-bars-track" aria-hidden="true">
              <i
                id={"#{@id}-bar-#{i}-fill"}
                data-tone={bar.tone}
                data-clipped={bar.clipped}
                style={
                  if(@orientation == "vertical",
                    do: "bottom: #{bar.start}%; height: #{bar.size}%",
                    else: "left: #{bar.start}%; width: #{bar.size}%"
                  )
                }
              ></i>
              <b
                :for={ref <- @refs}
                :if={@orientation == "horizontal" and ref.shown}
                class="widget-bars-ref"
                style={"left: #{ref.at}%"}
              ></b>
            </div>
            <span class="widget-bars-name" title={bar.label}>{bar.label}</span>
            <span id={"#{@id}-bar-#{i}-figure"} class="widget-bars-figure">
              <span class="sr-only">: </span>{@figure.(bar.value)}<span
                :if={bar.clipped}
                class="sr-only"
              >, past the end of the scale</span><span
                :if={bar.tone not in [nil, "neutral"]}
                class="sr-only"
              >, {String.downcase(tone_word(bar.tone))}</span>
            </span>
            <span :if={bar.note} class="widget-bars-note" title={bar.note}>
              <span class="sr-only">, </span>{bar.note}
            </span>
          </li>
        </ul>
        <p
          :if={@orientation == "vertical" and Enum.any?(@refs, &(&1.shown and &1.label))}
          class="widget-bars-legend"
          aria-hidden="true"
        >
          <span
            :for={{ref, i} <- Enum.with_index(@refs)}
            :if={ref.shown and ref.label}
            id={"#{@id}-ref-#{i}-label"}
            class="widget-bars-ref-label"
          >
            <i></i>{ref.label} <span class="widget-bars-ref-figure">{ref.figure}</span>
          </span>
        </p>
      </div>
    </figure>
    """
  end

  def widget_node(%{node: %{"type" => "chart"} = node} = assigns) do
    data = assigns.data
    axis = node["y"] || %{}
    kind = node["kind"] || "line"

    series =
      node["series"]
      |> Enum.with_index(1)
      |> Enum.map(fn {item, i} ->
        name = item["series"]
        {points, slots} = bucketed(data.series[name] || [], node, data)

        %{
          name: name,
          index: i,
          line: item["line"] || "solid",
          markers: item["points"] == true,
          label: item["label"] || data.declared[name]["label"] || name,
          unit: data.declared[name]["unit"],
          points: points,
          slots: slots
        }
      end)

    refs =
      for ref <- node["reference"] || [],
          value = resolve(ref["value"], data),
          is_number(value),
          do: %{value: value, label: ref["label"]}

    chart =
      WidgetChart.build(series,
        kind: kind,
        stack: node["stack"] == true,
        slots: if(kind == "bar", do: Enum.flat_map(series, & &1.slots), else: []),
        window: Spec.seconds(node["window"]),
        now: data.now,
        y_min: number_or_nil(resolve(axis["min"], data)),
        y_max: number_or_nil(resolve(axis["max"], data)),
        refs: Enum.map(refs, & &1.value)
      )

    unit_node = Map.put_new(node, "unit", axis["unit"] || hd(series).unit)
    window = Spec.seconds(node["window"])

    # The table lists the points the chart plots: those in its window, the
    # latest 100 of each series.
    shown = Enum.map(series, &{&1, WidgetChart.in_window(&1.points, window, data.now)})

    assigns =
      assign(assigns,
        chart: chart,
        series: series,
        refs: Enum.zip(refs, chart.refs),
        unit_node: unit_node,
        rows: for({s, points} <- shown, {at, v} <- Enum.take(points, -100), do: {s, at, v}),
        rows_cut: Enum.any?(shown, fn {_s, points} -> length(points) > 100 end),
        summary: chart_summary(node, series, unit_node, data),
        zone: data.zone,
        bucket: Bucket.parse(node["bucket"]),
        dashed: Enum.any?(series, &(&1.line == "dashed"))
      )

    ~H"""
    <figure id={@id} class="widget-chart min-w-0" data-kind={@node["kind"] || "line"}>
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
              :if={line.area}
              d={line.area}
              class="widget-chart-area"
              data-series={line.index}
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
            {axis_time(at, @zone, @bucket)}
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
          <caption>
            {@node["label"] || "Chart"}, {if(@rows_cut,
              do: "the latest 100 points of each series",
              else: "the points"
            )}
          </caption>
          <thead>
            <tr>
              <th scope="col">Series</th><th scope="col">{period_heading(@bucket)}</th><th scope="col">
                Value
              </th>
            </tr>
          </thead>
          <tbody>
            <%= for {s, at, v} <- @rows do %>
              <tr>
                <td>{s.label}</td>
                <td>{period(at, @zone, @bucket)}</td>
                <td>{format(v, Map.put(@unit_node, "unit", s.unit || @unit_node["unit"]))}</td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    </figure>
    """
  end

  # A series' points as a node draws them: gathered into its buckets when
  # it has them, in the widget's zone, with the starts of every bucket the
  # chart spans, so that bars leave a gap for a period with no points.
  defp bucketed(points, node, data) do
    case Bucket.parse(node["bucket"]) do
      nil ->
        {points, []}

      bucket ->
        points = Bucket.apply(points, bucket, data.zone)
        window = Spec.seconds(node["window"])
        start = window && DateTime.add(data.now, -window)

        slots =
          cond do
            points == [] ->
              []

            start ->
              Bucket.starts(start, data.now, bucket, data.zone)

            true ->
              Bucket.starts(elem(hd(points), 0), elem(List.last(points), 0), bucket, data.zone)
          end
          |> Enum.filter(&(is_nil(start) or DateTime.compare(&1, start) != :lt))

        {points, slots}
    end
  end

  # An instant on a chart's time axis: the date, or the time of day for
  # buckets shorter than a day.
  defp axis_time(at, zone, %{seconds: _}), do: clock(at, zone, "%H:%M")
  defp axis_time(at, zone, _bucket), do: day(at, zone)

  defp period_heading(%{days: _}), do: "Period"
  defp period_heading(_bucket), do: "Time"

  # A bucket's start as the period it is: a day, a week from a date, or a
  # time for a part of a day.
  defp period(at, zone, %{days: 1}), do: clock(at, zone, "%a %-d %b %Y")
  defp period(at, zone, %{days: 7}), do: "Week from " <> clock(at, zone, "%a %-d %b %Y")

  defp period(at, zone, %{days: n}),
    do: "#{n} days from " <> clock(at, zone, "%a %-d %b %Y")

  defp period(at, zone, _bucket), do: day(at, zone, :full)

  defp clock(at, zone, pattern) do
    at |> Zone.local(zone) |> Calendar.strftime(pattern)
  rescue
    _ -> Calendar.strftime(at, pattern)
  end

  # The progress node as a bar, with its marks along it.
  defp progress_line(assigns) do
    ~H"""
    <div id={@id} class="min-w-0">
      <div class="flex items-baseline justify-between gap-3">
        <span :if={@node["label"]} id={"#{@id}-label"} class="widget-label">{@node["label"]}</span>
        <span id={"#{@id}-figure"} class="ml-auto text-sm font-semibold tabular-nums">{@words}</span>
      </div>
      <div
        class={["widget-meter", @bar && @bar.above != [] && "has-above"]}
        data-detailed={@detailed}
      >
        <div :if={@bar && @bar.above != []} class="widget-marks widget-marks-above" aria-hidden="true">
          <.progress_mark :for={mark <- @bar.above} id={@id} mark={mark} />
        </div>
        <div
          id={"#{@id}-bar"}
          class="widget-bar"
          data-tone={@tone}
          data-clipped={@bar && @bar.clipped}
          role="meter"
          aria-labelledby={@node["label"] && "#{@id}-label"}
          aria-label={!@node["label"] && "Progress"}
          aria-valuemin="0"
          aria-valuemax={@measurable && @max}
          aria-valuenow={@measurable && Kernel.min(@value, @max)}
          aria-valuetext={@text}
        >
          <i
            :for={{section, i} <- Enum.with_index((@bar && @bar.sections) || [])}
            id={"#{@id}-section-#{i}"}
            data-tone={section.tone || @tone}
            data-end={section.end}
            style={"left: #{section.left}%; width: #{section.width}%"}
          ></i>
        </div>
        <b
          :for={mark <- (@bar && @bar.ticks) || []}
          class="widget-tick"
          data-mark={mark.index}
          style={"left: #{mark.left}%"}
          aria-hidden="true"
        ></b>
        <div :if={@bar && @bar.below != []} class="widget-marks" aria-hidden="true">
          <.progress_mark :for={mark <- @bar.below} id={@id} mark={mark} />
        </div>
      </div>
      <p
        :if={@bar && @bar.position}
        id={"#{@id}-position"}
        class="mt-1 text-xs text-ink-muted tabular-nums"
        aria-hidden="true"
      >
        {@bar.position}
      </p>
    </div>
    """
  end

  # The progress node as a ring or a gauge: the same sections and marks as
  # the bar, round a dial, with the share of max in its middle, and the
  # label, the figure, the marks and how far the value is from them beside
  # it in words.
  defp progress_dial(assigns) do
    style = assigns.node["style"]
    bar = assigns.bar

    arcs =
      if bar do
        last = length(bar.sections) - 1

        bar.sections
        |> Enum.with_index()
        |> Enum.flat_map(fn {section, i} ->
          from = section.left / 100 + if(i > 0, do: 0.012, else: 0)
          to = (section.left + section.width) / 100
          tone = section.tone || assigns.tone

          # Past what the dial can show, the end is drawn in dashes, as
          # the bar's end is cut into stripes.
          if i == last and bar.clipped and to - from > 0.08 do
            [
              %{d: WidgetChart.dial_arc(style, from, to - 0.06), tone: tone, clip: false, i: i},
              %{d: WidgetChart.dial_arc(style, to - 0.06, to), tone: tone, clip: true, i: "end"}
            ]
          else
            [%{d: WidgetChart.dial_arc(style, from, to), tone: tone, clip: false, i: i}]
          end
        end)
      else
        []
      end

    ticks =
      for mark <- (bar && bar.ticks) || [] do
        {x1, y1, x2, y2} = WidgetChart.dial_tick(style, mark.left / 100)
        %{index: mark.index, x1: x1, y1: y1, x2: x2, y2: y2}
      end

    assigns =
      assign(assigns,
        style: style,
        box: WidgetChart.dial_box(style),
        track: WidgetChart.dial_arc(style, 0, 1),
        arcs: arcs,
        dial_ticks: ticks,
        marks: (bar && bar.ticks) || [],
        share: assigns.measurable && number(assigns.value / assigns.max * 100, 0) <> "%"
      )

    ~H"""
    <div id={@id} class="widget-dial-node min-w-0" data-style={@style}>
      <div
        id={"#{@id}-bar"}
        class="widget-dial"
        data-clipped={@bar && @bar.clipped}
        role="meter"
        aria-labelledby={@node["label"] && "#{@id}-label"}
        aria-label={!@node["label"] && "Progress"}
        aria-valuemin="0"
        aria-valuemax={@measurable && @max}
        aria-valuenow={@measurable && Kernel.min(@value, @max)}
        aria-valuetext={@text}
      >
        <svg viewBox={@box} aria-hidden="true" focusable="false">
          <path d={@track} class="widget-dial-track" />
          <path
            :for={arc <- @arcs}
            id={"#{@id}-section-#{arc.i}"}
            d={arc.d}
            class="widget-dial-fill"
            data-tone={arc.tone}
            data-clip={arc.clip}
          />
          <line
            :for={t <- @dial_ticks}
            x1={t.x1}
            y1={t.y1}
            x2={t.x2}
            y2={t.y2}
            class="widget-dial-halo"
          />
          <line
            :for={t <- @dial_ticks}
            x1={t.x1}
            y1={t.y1}
            x2={t.x2}
            y2={t.y2}
            class="widget-dial-tick"
            data-mark={t.index}
          />
        </svg>
        <span class="widget-dial-share" aria-hidden="true">{@share || "–"}</span>
      </div>
      <div class="min-w-0 flex-1">
        <p :if={@node["label"]} id={"#{@id}-label"} class="widget-label">{@node["label"]}</p>
        <p id={"#{@id}-figure"} class="text-sm font-semibold tabular-nums">{@words}</p>
        <ul :if={@marks != []} class="widget-dial-marks" aria-hidden="true">
          <li :for={mark <- @marks} id={"#{@id}-mark-#{mark.index}"}>
            <span class="widget-mark-label">{mark_name(mark)}</span>
            <span class="widget-mark-value">{mark.figure}</span>
          </li>
        </ul>
        <p
          :if={@bar && @bar.position}
          id={"#{@id}-position"}
          class="mt-1 text-xs text-ink-muted tabular-nums"
          aria-hidden="true"
        >
          {@bar.position}
        </p>
      </div>
    </div>
    """
  end

  defp mark_name(%{index: "max"}), do: "Max"
  defp mark_name(%{label: label}), do: label

  defp number_or_nil(n) when is_number(n), do: n
  defp number_or_nil(_n), do: nil

  # What a screen reader hears for a chart: each series, over its window,
  # from its first figure to its last.
  defp chart_summary(node, series, unit_node, data) do
    window =
      [
        node["bucket"] && Bucket.words(node["bucket"]),
        node["stack"] == true && "stacked",
        node["window"] && "over #{window_words(node["window"])}"
      ]
      |> Enum.filter(&is_binary/1)
      |> case do
        [] ->
          ""

        [first | _] = words ->
          if(String.starts_with?(first, "over"), do: " ", else: ", ") <> Enum.join(words, ", ")
      end

    parts =
      for s <- series do
        node_for = Map.put(unit_node, "unit", s.unit || unit_node["unit"])
        window = Spec.seconds(node["window"])

        # The points as the chart draws them: those in the window, and a
        # line's value where it crosses either edge.
        points = WidgetChart.visible(s.points, window, data.now, node["kind"] || "line")

        case points do
          [] ->
            "#{s.label}: no points"

          [{_, v}] ->
            "#{s.label}: #{format(v, node_for)}"

          [{_, a} | _] ->
            "#{s.label}: from #{format(a, node_for)} to " <>
              format(elem(List.last(points), 1), node_for) <>
              if(node["bucket"],
                do:
                  ", highest #{format(points |> Enum.map(&elem(&1, 1)) |> Enum.max(), node_for)}",
                else: ""
              )
        end
      end

    "#{node["label"] || "Chart"}#{window}. " <> Enum.join(parts, "; ") <> "."
  end

  defp spark_summary(label, window, bucket, last, target, node) do
    [
      label,
      bucket && Bucket.words(bucket),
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

  attr :id, :string, required: true
  attr :mark, :map, required: true

  defp progress_mark(assigns) do
    ~H"""
    <span
      id={"#{@id}-mark-#{@mark.index}"}
      class="widget-mark"
      data-align={@mark.align}
      style={"left: #{@mark.left}%"}
    >
      <span :if={@mark.label} class="widget-mark-label">{@mark.label}</span>
      <span class="widget-mark-value">{@mark.figure}</span>
    </span>
    """
  end

  # The frame an image sits in, so that the card does not move when the
  # picture loads: a shape from aspect, a height from height, or else the
  # picture's own shape (16:9 while there is none), never taller than the
  # largest height.
  defp image_frame(%{"aspect" => aspect}, _meta) do
    [w, h] = String.split(aspect, ":")
    %{class: "widget-image-shaped", style: "aspect-ratio: #{w} / #{h}"}
  end

  defp image_frame(%{"height" => height}, _meta),
    do: %{class: "widget-image-height-#{height}", style: nil}

  # Narrower than the card when the height limit would leave bars beside
  # the picture.
  defp image_frame(_node, %{"width" => w, "height" => h}),
    do: %{
      class: "widget-image-natural",
      style: "aspect-ratio: #{w} / #{h}; max-width: calc(20rem * #{w} / #{h})"
    }

  defp image_frame(_node, _meta),
    do: %{class: "widget-image-natural", style: "aspect-ratio: 16 / 9"}

  # An image's alt or caption, which may come from a value: one line of at
  # most 200 characters, as a literal one is, whatever the data holds, and
  # nil when blank.
  defp line_or_nil(text) when is_binary(text) do
    line =
      text
      |> String.replace(~r/[\x00-\x1f\x7f-\x9f\x{2028}\x{2029}]+/u, " ")
      |> String.slice(0, 200)

    if Joseph.Widgets.Spec.blank?(line), do: nil, else: line
  end

  defp line_or_nil(_text), do: nil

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

  # The sign is kept apart, since the whole part of -0.5 is "-0", which
  # as a number is 0 and would lose it. A figure that rounds to nothing
  # has no sign.
  defp regroup("-" <> text) do
    digits = regroup(text)
    if String.trim(digits, "0") in ["", "."], do: digits, else: "-" <> digits
  end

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

      "amount" ->
        format(value, node)

      "remaining" when value > max ->
        format(value - max, node) <> " over"

      "remaining" ->
        format(max - value, node) <> " left"

      _value ->
        plain = Map.delete(node, "unit")
        format(value, plain) <> " of " <> format(max, node)
    end
  end

  # The bar's geometry: how far it reaches, the filled sections with their
  # tones, the marks and the words that go with them. The bar runs from 0
  # to max, or past max to the value or the furthest mark, up to twice max;
  # a value past that fills the bar and marks it clipped. Past max there is
  # always a tick at max.
  defp progress_bar(value, max, node, data) do
    marks =
      for {mark, i} <- Enum.with_index(node["marks"] || []),
          at = resolve(mark["at"], data),
          is_number(at) and at >= 0,
          do: %{index: i, at: at, label: mark["label"], figure: format(at, node)}

    top = Enum.max([max, value | Enum.map(marks, & &1.at)])
    domain = Kernel.min(top, 2 * max)

    marks =
      if value > max and not Enum.any?(marks, &(&1.at == max)),
        do: marks ++ [%{index: "max", at: max, label: nil, figure: format(max, node)}],
        else: marks

    shown =
      marks
      |> Enum.filter(&(&1.at <= domain))
      |> Enum.sort_by(& &1.at)
      |> Enum.map(
        &Map.merge(&1, %{left: percent(&1.at, domain), align: align_mark(&1.at, domain)})
      )
      |> place_marks()

    %{
      sections: sections(value, domain, node, data),
      clipped: value > domain,
      ticks: shown,
      above: Enum.filter(shown, &(&1.place == :above)),
      below: Enum.filter(shown, &(&1.place == :below)),
      position: if(node["marks"], do: position(value, marks, node)),
      summary:
        [
          marks != [] &&
            Enum.map_join(marks, ", ", fn mark ->
              Enum.join(Enum.reject([mark.label || "Max", mark.figure], &is_nil/1), " ")
            end),
          node["marks"] && position(value, marks, node)
        ]
        |> Enum.filter(&is_binary/1)
    }
  end

  defp percent(x, domain),
    do: (x / domain * 100) |> Kernel.min(100.0) |> Kernel.max(0.0) |> Float.round(1)

  defp align_mark(at, domain) do
    cond do
      at / domain < 0.08 -> "start"
      at / domain > 0.92 -> "end"
      true -> "centre"
    end
  end

  # A label too near the one before it below the bar goes above it.
  defp place_marks(marks) do
    {placed, _last} =
      Enum.map_reduce(marks, nil, fn mark, last_below ->
        if last_below && mark.left - last_below < 22,
          do: {Map.put(mark, :place, :above), last_below},
          else: {Map.put(mark, :place, :below), mark.left}
      end)

    placed
  end

  # The filled part: one section in the bar's tone, or with segments one
  # for each section the value reaches. A boundary not yet known, or below
  # the one before it, makes an empty section; past the last boundary the
  # last tone goes on.
  defp sections(value, domain, %{"segments" => segments}, data) when is_list(segments) do
    last = length(segments) - 1

    {sections, _from} =
      segments
      |> Enum.with_index()
      |> Enum.flat_map_reduce(0, fn {segment, i}, from ->
        to =
          case {i, resolve(segment["to"], data)} do
            {^last, _} -> :infinity
            {_, to} when is_number(to) -> Kernel.max(to, from)
            _ -> from
          end

        stop = if to == :infinity, do: value, else: Kernel.min(to, value)

        if stop > from,
          do:
            {[section(from, stop, domain, segment["tone"])],
             if(to == :infinity, do: from, else: to)},
          else: {[], if(to == :infinity, do: from, else: to)}
      end)

    sections
    |> Enum.reject(&(&1.width == 0))
    |> mark_end()
  end

  defp sections(value, domain, _node, _data),
    do: if(value > 0, do: mark_end([section(0, value, domain, nil)]), else: [])

  defp section(from, to, domain, tone) do
    left = percent(from, domain)
    %{left: left, width: Float.round(percent(to, domain) - left, 1), tone: tone, end: false}
  end

  defp mark_end([]), do: []
  defp mark_end(sections), do: List.update_at(sections, -1, &%{&1 | end: true})

  # How far the value is from the marks either side of it, in words.
  defp position(value, marks, node) do
    name = fn mark -> mark.label || format(mark.at, node) end
    sorted = Enum.sort_by(marks, & &1.at)
    passed = sorted |> Enum.filter(&(&1.at <= value)) |> List.last()
    next = Enum.find(sorted, &(&1.at > value))

    parts =
      cond do
        passed && passed.at == value ->
          ["at " <> name.(passed)]

        true ->
          [
            passed && format(value - passed.at, node) <> " over " <> name.(passed),
            next && format(next.at - value, node) <> " under " <> name.(next)
          ]
      end
      |> Enum.filter(&is_binary/1)

    case parts do
      [] -> nil
      [first | rest] -> Enum.join([upcase_first(first) | rest], ", ")
    end
  end

  defp upcase_first(<<c, rest::binary>>) when c in ?a..?z, do: <<c - 32>> <> rest
  defp upcase_first(text), do: text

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

  # Bars --------------------------------------------------------------------

  # A bars node's empty text, which may come from a value: one line, and a
  # plain default when it is blank.
  defp bars_empty(text) when is_binary(text) do
    line = text |> String.replace(~r/[\x00-\x1f\x7f]+/, " ") |> String.slice(0, 120)
    if String.trim(line) == "", do: "Nothing to show", else: line
  end

  defp bars_empty(_text), do: "Nothing to show"

  # The scale and the references in words, once for the whole node.
  defp bars_summary(%{bars: bars, refs: refs, lo: lo, hi: hi}, node, figure) do
    count = if length(bars) == 1, do: "1 bar", else: "#{length(bars)} bars"

    [
      "#{node["label"] || count}#{if node["label"], do: ", #{count}"}, on a scale from " <>
        figure.(lo) <> " to " <> figure.(hi)
      | Enum.map(refs, fn ref -> "#{ref.label || "Reference"} at #{figure.(ref.value)}" end)
    ]
    |> Enum.join("; ")
    |> Kernel.<>(".")
  end
end
