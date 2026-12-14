defmodule Joseph.Widgets.Spec do
  @moduledoc """
  What a widget may say, and the checks on it.

  A widget's spec is JSON: a title and a few settings, the data slots it
  declares (`data.values`, a map from a slot's name to its type), and a
  `body`, one node of the layout. A node is an object with a `type` from
  `@nodes`, and each of its fields has a kind that says what it takes. The
  checks (`validate/1`) and the JSON Schema that agents are given
  (`json_schema/0`) are both made from that one table, so they cannot
  disagree.

  Wherever a node takes a value, it takes a literal of the right type or a
  binding to a declared slot, `{"$value": "eaten"}`. A number may also be
  bound to the latest point of a declared series, `{"$series": "weight"}`,
  and a chart or sparkline draws series bound so. Nothing else is
  allowed: an unknown key, an unknown type, a binding to a slot that is not
  declared or is of the wrong type, or a string over its length is a
  problem, reported with its JSON path. No field takes HTML, CSS, a class
  name or a colour. Icons come from `icons/0`, because `<.icon>` turns
  the name into a class; the names are written out in full here so that
  Tailwind finds them (`assets/css/app.css` reads this folder).

  A spec that passes comes back with only the keys it may have, and
  `size` filled in.
  """

  alias Joseph.Widgets.{Bucket, Images}

  @value_types ~w(number string boolean instant markdown items)
  @tones ~w(ok warn bad info neutral)
  @formats ~w(number integer percent duration bytes currency)
  @gaps ~w(s m l)

  @icons ~w(
    hero-academic-cap hero-arrow-trending-down hero-arrow-trending-up hero-banknotes
    hero-battery-0 hero-battery-50 hero-battery-100 hero-beaker hero-bell hero-bolt
    hero-book-open hero-briefcase hero-bug-ant hero-building-office hero-cake
    hero-calendar hero-calendar-days hero-camera hero-chart-bar hero-chart-pie
    hero-check-circle hero-circle-stack hero-clipboard-document-check hero-clock
    hero-cloud hero-cloud-arrow-up hero-code-bracket hero-cog-6-tooth hero-command-line
    hero-cpu-chip hero-credit-card hero-currency-pound hero-document-text hero-envelope
    hero-exclamation-triangle hero-face-smile hero-film hero-fire hero-flag hero-gift
    hero-globe-alt hero-hand-thumb-up hero-heart hero-home hero-inbox
    hero-information-circle hero-light-bulb hero-link hero-list-bullet hero-lock-closed
    hero-map-pin hero-moon hero-musical-note hero-newspaper hero-pause hero-play
    hero-presentation-chart-line hero-rocket-launch hero-scale hero-server
    hero-server-stack hero-shield-check hero-shopping-cart hero-signal hero-sparkles
    hero-squares-2x2 hero-star hero-sun hero-ticket hero-trophy hero-truck hero-user
    hero-users hero-wifi hero-wrench-screwdriver hero-x-circle
  )

  @id ~r/\A[a-z0-9][a-z0-9-]{0,47}\z/
  @slot ~r/\A[a-z][a-z0-9_]{0,31}\z/
  @duration ~r/\A([1-9][0-9]{0,3})([smhdw])\z/
  @currency ~r/\A[A-Z]{3}\z/
  # What a line of text cannot hold: control characters (C0, DEL and C1)
  # and line breaks, the Unicode line and paragraph separators among them.
  @not_in_line ~r/[\x00-\x1f\x7f-\x9f\x{2028}\x{2029}]/u
  # Text that shows nothing: spaces, format characters such as U+200B and
  # U+FEFF, and the characters drawn blank (U+2800, the Hangul fillers,
  # the combining grapheme joiner, variation selectors and the like).
  @blank ~r/\A[\s\p{Zs}\p{Cf}\x{034F}\x{115F}\x{1160}\x{17B4}\x{17B5}\x{180B}-\x{180F}\x{2800}\x{3164}\x{FE00}-\x{FE0F}\x{FFA0}\x{E0100}-\x{E01EF}]*\z/u

  @max_children 20
  @min_tabs 2
  @max_tabs 4
  @max_tab_label 20
  @max_slots 50
  @max_series 20
  @max_chart_series 6
  @max_marker_points 60
  @max_string 500
  @max_marks 6
  @max_segments 6
  @max_markdown 8 * 1024
  @max_items 20
  @max_item_value 1.0e15

  # Field kinds:
  #   :nodes             a list of nodes
  #   {:value, types}    a literal of one of `types`, or a binding to a slot of one
  #   {:text, max}       a line of plain text, at most `max` characters
  #   {:enum, choices}
  #   {:integer, min, max}
  #   :currency          an ISO 4217 code
  #   :tones             a map from a value to a tone
  #   :thresholds        [{"at": fraction, "tone": tone}]
  #   :marks             [{"at": number, "label": text}], a number or a binding
  #   :segments          [{"to": number, "tone": tone}], a number or a binding;
  #                      the last may leave out to
  #   :duration          a length of time such as 30d
  #   :series            a binding to a declared series, {"$series": name}
  #   :delta             a number, as {:value, ["number"]}, or the change in a
  #                      series over a length of time: {"series": name, "over": "7d"}
  #   :chart_series      [{"series": name, "label": text, "line": solid | dashed,
  #                        "points": true | false}]
  #   :references        [{"value": number, "label": text}]
  #   :axis              {"min": number, "max": number, "unit": text}
  #   :bucket            {"every": a duration, "op": one of Bucket.ops/0}; see
  #                      Joseph.Widgets.Bucket
  #   {:line, max}       a line of plain text of at most `max` characters, or a
  #                      binding to a string slot
  #   :image             the name of an image in the widget's folder, such as
  #                      radar.png, or a binding to a string slot that holds one
  #   :items             a binding to an items slot, or a literal list of items
  #                      as `items_problems/2` checks them
  #   :tabs              [{"label": text, "body": a node}], #{@min_tabs} to
  #                      #{@max_tabs} of them, labels short, not blank and
  #                      different from one another
  @label {:text, 60}
  @unit {:text, 16}

  @nodes %{
    "stack" => %{
      required: ["children"],
      doc: "Nodes one above the other.",
      fields: %{"children" => :nodes, "gap" => {:enum, @gaps}}
    },
    "row" => %{
      required: ["children"],
      doc: "Nodes side by side, wrapping onto more lines when narrow.",
      fields: %{
        "children" => :nodes,
        "gap" => {:enum, @gaps},
        "align" => {:enum, ~w(start centre end)}
      }
    },
    "markdown" => %{
      required: ["text"],
      doc:
        "Text, lists, tables and links, as Markdown. Links go only to http, https and " <>
          "mailto addresses, and any HTML is shown as written.",
      fields: %{"text" => {:value, ~w(markdown string)}}
    },
    "stat" => %{
      required: ["value"],
      doc: "One figure, large, with an optional change beside it.",
      fields: %{
        "value" => {:value, ~w(number string)},
        "label" => @label,
        "format" => {:enum, @formats},
        "decimals" => {:integer, 0, 6},
        "currency" => :currency,
        "unit" => @unit,
        "delta" => :delta,
        "good" => {:enum, ~w(up down)}
      }
    },
    "progress" => %{
      required: ["value", "max"],
      doc:
        "A figure against a target, as a bar. marks draw labelled ticks at values, such " <>
          "as a target. segments colour the filled part by section: from 0 to the first " <>
          "segment's to in its tone, then to the next to in the next tone, and past the " <>
          "last to in the last tone, which may leave to out. Without segments the whole " <>
          "filled part takes the tone of the highest threshold reached, or over past max. " <>
          "A value past max stretches the bar, up to twice max, with a tick at max, so " <>
          "that how far over it is shows. style ring draws it as a circle and gauge as an " <>
          "open arc, with the same sections, marks and words; the bar is the default. show " <>
          "picks the figure: value (the default) reads 9,820 of 10,980 kcal, amount only " <>
          "9,820 kcal (a screen reader still hears the max), percent the share of max and " <>
          "remaining how much is left or over.",
      # Fields that cannot be given together, with the reason.
      conflicts: [
        {"segments", "thresholds", "segments colour the bar by section, so thresholds go"},
        {"segments", "over", "past max the last segment's tone applies, so over goes"}
      ],
      fields: %{
        "value" => {:value, ~w(number)},
        "max" => {:value, ~w(number)},
        "label" => @label,
        "format" => {:enum, @formats},
        "decimals" => {:integer, 0, 6},
        "currency" => :currency,
        "unit" => @unit,
        "show" => {:enum, ~w(value percent remaining amount)},
        "style" => {:enum, ~w(bar ring gauge)},
        "over" => {:enum, @tones},
        "thresholds" => :thresholds,
        "marks" => :marks,
        "segments" => :segments
      }
    },
    "status" => %{
      required: ["value"],
      doc:
        "A state in words, with an icon and a colour from tones, which maps each value " <>
          "to ok, warn, bad, info or neutral. A value not in tones shows as unknown.",
      fields: %{
        "value" => {:value, ~w(string boolean)},
        "label" => @label,
        "tones" => :tones
      }
    },
    "timestamp" => %{
      required: ["value"],
      doc:
        "An instant, shown in the reader's time zone: relative (in 3 d 4 h, 2 h ago), " <>
          "absolute (the date and time), or countdown (3 d 4 h to go).",
      fields: %{
        "value" => {:value, ~w(instant)},
        "label" => @label,
        "style" => {:enum, ~w(relative absolute countdown)}
      }
    },
    "sparkline" => %{
      required: ["series"],
      doc:
        "A small line of a series' recent points, with the latest value beside it when " <>
          "show_last is true, and a dashed line at target.",
      fields: %{
        "series" => :series,
        "label" => @label,
        "window" => :duration,
        "bucket" => :bucket,
        "show_last" => {:enum, [true, false]},
        "target" => {:value, ~w(number)},
        "format" => {:enum, @formats},
        "decimals" => {:integer, 0, 6},
        "currency" => :currency,
        "unit" => @unit
      }
    },
    "image" => %{
      required: ["source", "alt"],
      doc:
        "A picture kept in the widget's own folder, set with images in set_widget_data " <>
          "(PNG, JPEG, WebP or GIF, copied from a task's files area; nothing is fetched " <>
          "from another address). source is the image's name, such as radar.png, or a " <>
          "binding to a string value holding one, so the data can switch pictures. alt " <>
          "says what the picture shows for those who cannot see it, and is required; an " <>
          "image that only decorates takes alt \"\" with decorative true. caption is shown " <>
          "under it. fit contain (the default) shows the whole picture, cover fills the " <>
          "frame and crops. aspect fixes the frame's shape, or height its height (s, m or " <>
          "l); without either the frame takes the picture's own shape. A name with no " <>
          "image yet shows an empty frame.",
      conflicts: [
        {"aspect", "height", "the frame takes one of a shape or a height"}
      ],
      needs: [
        {"decorative", true, "alt", [""], "a decorative image has an empty alt"},
        {"alt", "", "decorative", [true],
         "an empty alt hides the picture from screen readers, so say decorative true"}
      ],
      fields: %{
        "source" => :image,
        "alt" => {:line, 200},
        "decorative" => {:enum, [true, false]},
        "caption" => {:line, 200},
        "fit" => {:enum, ~w(contain cover)},
        "aspect" => {:enum, ~w(1:1 4:3 3:2 16:9 21:9 3:4 2:3 9:16)},
        "height" => {:enum, ~w(s m l)}
      }
    },
    "chart" => %{
      required: ["series"],
      doc:
        "A chart of up to #{@max_chart_series} series over time, as lines, bars or areas " <>
          "(a line filled down to the axis). stack true piles the series on one another, " <>
          "for areas or bars; a series with no point at a time counts as 0 there, so it " <>
          "suits bucketed series. bucket gathers each series' points into periods of the " <>
          "clock in the widget's tz and draws one figure for each, such as daily totals of " <>
          "meal entries; a period with no points has no bar. window " <>
          "keeps the points from that long before now (a point either side is kept so a " <>
          "line runs to the edge). A series with points true gets a dot at each reading (a " <>
          "line or area chart only, and not once it has more than #{@max_marker_points} points " <>
          "showing). A series drawn dashed suits a target trend: two points, " <>
          "the start and the goal. reference draws a horizontal line at a value, such as " <>
          "a daily target.",
      # A field that only some values of another field allow.
      needs: [{"stack", true, "kind", ~w(area bar), "only areas and bars stack"}],
      fields: %{
        "series" => :chart_series,
        "kind" => {:enum, ~w(line bar area)},
        "stack" => {:enum, [true, false]},
        "bucket" => :bucket,
        "label" => @label,
        "window" => :duration,
        "y" => :axis,
        "reference" => :references,
        "format" => {:enum, @formats},
        "decimals" => {:integer, 0, 6},
        "currency" => :currency,
        "unit" => @unit
      }
    },
    "tabs" => %{
      required: ["tabs"],
      doc:
        "Two to #{@max_tabs} views of the card, one shown at a time under a row of " <>
          "tabs the reader switches between, such as Today and Last 7 days. Each tab " <>
          "has a short label (at most #{@max_tab_label} characters, each different) and a " <>
          "body, any node, whose nodes count towards the card's limits on nodes and " <>
          "depth. Every view is drawn with the card, so switching is instant, and the " <>
          "tab chosen is remembered on each device. default is the number of the tab " <>
          "shown first, counting from 0 (0 when left out). label names the row of tabs " <>
          "for screen readers, and is not shown; without it the card's title does.",
      fields: %{
        "tabs" => :tabs,
        "default" => {:integer, 0, @max_tabs - 1},
        "label" => @label
      }
    },
    "bars" => %{
      required: ["items"],
      doc:
        "A bar for each item of a list the data chooses, such as the nutrients off pace " <>
          "today: items is a binding to an items value (or a literal list), each item " <>
          "{label, value, tone, note}, so the bars and how many there are follow the data. " <>
          "Each bar takes its item's tone, or the node's tone, and its figure is written " <>
          "with format. reference draws a line across the bars at a value, such as 1 " <>
          "labelled On pace for percentages. The scale runs from 0 to max, or without max " <>
          "to the largest value or reference, but no further than twice the largest " <>
          "reference, so one far-off bar does not flatten the rest; a bar past the scale " <>
          "is cut off with a striped end and its figure still says how far it goes. " <>
          "orientation horizontal (the default) suits a narrow card; vertical stands the " <>
          "bars up. empty is shown when the list is empty, such as Everything's on pace.",
      fields: %{
        "items" => :items,
        "label" => @label,
        "orientation" => {:enum, ~w(horizontal vertical)},
        "tone" => {:enum, @tones},
        "max" => {:value, ~w(number)},
        "reference" => :references,
        "empty" => {:line, 120},
        "format" => {:enum, @formats},
        "decimals" => {:integer, 0, 6},
        "currency" => :currency,
        "unit" => @unit
      }
    }
  }

  @doc "The most tabs a tabs node may have."
  def max_tabs, do: @max_tabs

  @doc "The most items a list may hold."
  def max_items, do: @max_items

  @doc "The most points a series may show and still be drawn with dots."
  def max_marker_points, do: @max_marker_points

  @top %{
    "title" => {:text, 80},
    "description" => {:text, 280},
    "icon" => {:enum, @icons},
    "size" => {:enum, ~w(half full)},
    "tz" => :zone,
    "stale_after" => :duration,
    "data" => :data,
    "body" => :node
  }

  def node_types, do: @nodes |> Map.keys() |> Enum.sort()
  def value_types, do: @value_types
  def icons, do: @icons
  def tones, do: @tones
  def max_markdown, do: @max_markdown
  def max_series, do: @max_series

  @doc "Whether `id` may name a widget."
  def id?(id) when is_binary(id), do: Regex.match?(@id, id)
  def id?(_id), do: false

  @doc "Whether `name` may name a value or a series."
  def slot?(name) when is_binary(name), do: Regex.match?(@slot, name)
  def slot?(_name), do: false

  @doc """
  A duration such as `30m` or `2h` in seconds, or `nil`. The units are
  `s`, `m`, `h`, `d` and `w`.
  """
  def seconds(text) when is_binary(text) do
    case Regex.run(@duration, text) do
      [_, n, unit] -> String.to_integer(n) * unit_seconds(unit)
      nil -> nil
    end
  end

  def seconds(_text), do: nil

  defp unit_seconds("s"), do: 1
  defp unit_seconds("m"), do: 60
  defp unit_seconds("h"), do: 3600
  defp unit_seconds("d"), do: 86_400
  defp unit_seconds("w"), do: 604_800

  @doc """
  Checks a spec. Returns `{:ok, spec}` with the spec as it will be kept, or
  `{:error, problems}`, a list of `%{path: json_pointer, message: text}`.

  `limits` may give `:max_nodes` (60) and `:max_depth` (6).
  """
  def validate(spec, limits \\ []) do
    max_nodes = Keyword.get(limits, :max_nodes, 60)
    max_depth = Keyword.get(limits, :max_depth, 6)

    if is_map(spec) do
      slots = declared(spec["data"])

      problems =
        unknown_keys(spec, Map.keys(@top), "") ++
          required(spec, ["title", "body"], "") ++
          Enum.flat_map(@top, fn {key, kind} ->
            if Map.has_key?(spec, key),
              do: check_top(kind, spec[key], "/" <> key, slots),
              else: []
          end)

      count = count_nodes(spec["body"])

      problems =
        problems ++
          if(count > max_nodes,
            do: [
              problem("/body", "the body has #{count} nodes; at most #{max_nodes} are allowed")
            ],
            else: []
          ) ++
          if(depth(spec["body"]) > max_depth,
            do: [problem("/body", "the body is nested more than #{max_depth} levels deep")],
            else: []
          )

      if problems == [] do
        {:ok,
         spec
         |> Map.take(Map.keys(@top))
         |> Map.put_new("size", "half")
         |> Map.put("data", %{"values" => slots.values, "series" => slots.series})}
      else
        {:error, problems}
      end
    else
      {:error, [problem("", "the spec must be a JSON object")]}
    end
  end

  @doc """
  Checks a change to a widget's values against the slots `declared` (a
  map from name to type). `nil` for a value removes it. Returns
  `{:ok, values}` or `{:error, problems}`.
  """
  def validate_values(values, declared) when is_map(values) do
    problems =
      Enum.flat_map(values, fn {name, value} ->
        path = "/values/" <> to_string(name)

        case declared[name] do
          nil ->
            [problem(path, "the widget declares no value #{inspect(name)}#{choices(declared)}")]

          _type when is_nil(value) ->
            []

          "items" ->
            items_problems(value, path)

          type ->
            if literal?(value, type),
              do: [],
              else: [problem(path, "expected #{article(type)}, got #{describe(value)}")]
        end
      end)

    if problems == [],
      do: {:ok, Map.new(values, fn {k, v} -> {k, normal(v, declared[k])} end)},
      else: {:error, problems}
  end

  def validate_values(_values, _declared),
    do: {:error, [problem("/values", "values must be an object of name to value")]}

  defp choices(declared) when map_size(declared) == 0, do: "; it declares none"

  defp choices(declared),
    do: "; it has: " <> (declared |> Map.keys() |> Enum.sort() |> Enum.join(", "))

  # An instant is kept in UTC, so that the file reads the same whatever
  # offset the agent gave. `nil` removes a value, whatever its type.
  defp normal(nil, _type), do: nil

  defp normal(value, "instant") do
    {:ok, at, _offset} = DateTime.from_iso8601(value)
    at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  end

  defp normal(value, _type), do: value

  @max_points 50_000

  @doc """
  Checks points for the series `declared` (a map from name to its unit and
  label), as `%{"weight" => [%{"t" => time, "v" => number}]}`. A time is an
  ISO 8601 instant with an offset, or a date, which is the start of that
  day in `zone`. Returns `{:ok, %{name => [{%DateTime{}, number}]}}`, each
  list sorted by time with only the last point given for a time, or
  `{:error, problems}`.
  """
  def validate_points(series, declared, zone) when is_map(series) do
    {points, problems} =
      Enum.reduce(series, {%{}, []}, fn {name, list}, {points, problems} ->
        path = "/series/" <> to_string(name)

        cond do
          not Map.has_key?(declared, name) ->
            {points,
             problems ++
               [
                 problem(
                   path,
                   "the widget declares no series #{inspect(name)}#{choices(declared)}"
                 )
               ]}

          not is_list(list) ->
            {points, problems ++ [problem(path, ~s(expected a list of {"t": time, "v": number}))]}

          length(list) > @max_points ->
            {points, problems ++ [problem(path, "at most #{@max_points} points in one call")]}

          true ->
            {good, bad} =
              list
              |> Enum.with_index()
              |> Enum.map(fn {point, i} -> point(point, "#{path}/#{i}", zone) end)
              |> Enum.split_with(&match?({:ok, _}, &1))

            {Map.put(points, name, good |> Enum.map(&elem(&1, 1)) |> tidy()),
             problems ++ Enum.map(bad, &elem(&1, 1))}
        end
      end)

    if problems == [], do: {:ok, points}, else: {:error, Enum.take(problems, 20)}
  end

  def validate_points(_series, _declared, _zone),
    do: {:error, [problem("/series", "series must be an object of name to points")]}

  defp point(%{"t" => t, "v" => v} = point, path, zone) when is_number(v) do
    cond do
      map_size(point) != 2 ->
        {:error, problem(path, "a point has t and v alone")}

      at = instant(t, zone) ->
        {:ok, {at, v}}

      true ->
        {:error,
         problem(path <> "/t", "expected a date such as 2026-12-11 or an instant with an offset")}
    end
  end

  defp point(_point, path, _zone),
    do: {:error, problem(path, ~s(expected {"t": a date or instant, "v": a number}))}

  @doc """
  The instant a point's time names: an instant with an offset, in UTC to
  the second, or a date as the start of that day in `zone`. `nil` for
  anything else.
  """
  def instant(text, zone) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} ->
        DateTime.truncate(at, :second)

      _ ->
        case Date.from_iso8601(text) do
          {:ok, date} ->
            date
            |> NaiveDateTime.new!(~T[00:00:00])
            |> Joseph.Schedules.Zone.instants(zone)
            |> hd()

          _ ->
            nil
        end
    end
  end

  def instant(_text, _zone), do: nil

  @doc """
  The values a spec's body binds to a line of text (an image's `alt` or
  `caption`, a bars node's `empty`), as `%{name => {max, field}}`. A value given for one is held
  to what the line itself would be (`check_bound_lines/2`), since a value
  can be any string of up to #{@max_string} characters.
  """
  def line_bindings(%{"body" => body}), do: line_bindings(body, %{})
  def line_bindings(_spec), do: %{}

  defp line_bindings(%{"type" => type} = node, acc) when is_map_key(@nodes, type) do
    Enum.reduce(@nodes[type].fields, acc, fn
      {key, :nodes}, acc ->
        node |> Map.get(key, []) |> List.wrap() |> Enum.reduce(acc, &line_bindings/2)

      # Each tab's body is a node like any child.
      {key, :tabs}, acc ->
        for %{"body" => body} <- List.wrap(node[key]), reduce: acc do
          acc -> line_bindings(body, acc)
        end

      {key, {:line, max}}, acc ->
        case node[key] do
          %{"$value" => name} when is_binary(name) ->
            Map.update(acc, name, {max, key}, fn {other, field} ->
              {min(max, other), if(key == "alt", do: key, else: field)}
            end)

          _ ->
            acc
        end

      _field, acc ->
        acc
    end)
  end

  defp line_bindings(_node, acc), do: acc

  @doc """
  Checks the `values` being set that `spec` binds to a line of text: each
  must be a line (no line breaks or control characters) of at most its
  line's length, and one bound to an `alt` must not be blank. Returns a
  list of problems.
  """
  def check_bound_lines(values, spec) when is_map(values) do
    bindings = line_bindings(spec)

    for {name, value} <- values,
        is_binary(value),
        {max, field} <- [bindings[name]],
        message = bound_line_problem(value, max, field),
        do: problem("/values/#{name}", message)
  end

  def check_bound_lines(_values, _spec), do: []

  defp bound_line_problem(value, max, field) do
    cond do
      String.length(value) > max ->
        "this value is shown as #{field}, a line of text of at most #{max} characters"

      String.match?(value, @not_in_line) ->
        "this value is shown as #{field}, a line of text with no line breaks"

      field == "alt" and blank?(value) ->
        "this value is shown as alt, which says what the picture shows, so it cannot " <>
          "be blank or only invisible characters"

      true ->
        nil
    end
  end

  @doc "Points sorted by time, with the last one given for each time kept."
  def tidy(points) do
    points
    |> Enum.reverse()
    |> Enum.uniq_by(fn {at, _v} -> DateTime.to_unix(at) end)
    |> Enum.sort_by(fn {at, _v} -> DateTime.to_unix(at) end)
  end

  @doc "Whether `value` is a literal of the value type `type`."
  def literal?(value, "items"), do: items_problems(value, "") == []
  def literal?(value, "number"), do: is_number(value)

  def literal?(value, "string"),
    do: is_binary(value) and String.length(value) <= @max_string

  def literal?(value, "boolean"), do: is_boolean(value)

  def literal?(value, "instant"),
    do: is_binary(value) and match?({:ok, _at, _offset}, DateTime.from_iso8601(value))

  # Counted in characters, as the JSON Schema's maxLength counts them.
  def literal?(value, "markdown"),
    do: is_binary(value) and String.length(value) <= @max_markdown

  def literal?(_value, _type), do: false

  # The slots a spec declares, as far as they are well formed. A bad one
  # is reported by check_top(:data, ...).
  defp declared(%{} = data) do
    values =
      for {name, type} <- map_or_empty(data["values"]),
          Regex.match?(@slot, name),
          type in @value_types,
          into: %{},
          do: {name, type}

    series =
      for {name, about} <- map_or_empty(data["series"]),
          Regex.match?(@slot, name),
          is_map(about),
          into: %{},
          do: {name, Map.take(about, ["unit", "label"])}

    %{values: values, series: series}
  end

  defp declared(_data), do: %{values: %{}, series: %{}}

  defp map_or_empty(%{} = map), do: map
  defp map_or_empty(_other), do: %{}

  defp check_top({:text, max}, value, path, _slots), do: text(value, max, path)
  defp check_top({:enum, choices}, value, path, _slots), do: enum(value, choices, path)

  defp check_top(:zone, value, path, _slots) do
    if is_binary(value) and Joseph.Schedules.Zone.valid?(value),
      do: [],
      else: [problem(path, "expected an IANA time zone such as Europe/London")]
  end

  defp check_top(:duration, value, path, _slots) do
    if seconds(value),
      do: [],
      else: [problem(path, "expected a length of time such as 30m, 2h or 1d")]
  end

  # `values` and `series` may be left out, but one given must be an
  # object, null included, as the JSON Schema says.
  defp check_top(:data, %{} = data, path, _slots) do
    unknown_keys(data, ["values", "series"], path) ++
      case Map.fetch(data, "series") do
        :error -> []
        {:ok, series} -> check_series_declared(series, path <> "/series")
      end ++
      case Map.fetch(data, "values") do
        :error ->
          []

        {:ok, %{} = values} when map_size(values) > @max_slots ->
          [problem(path <> "/values", "at most #{@max_slots} values may be declared")]

        {:ok, %{} = values} ->
          Enum.flat_map(values, fn {name, type} ->
            slot_path = path <> "/values/" <> name

            cond do
              not Regex.match?(@slot, name) ->
                [
                  problem(
                    slot_path,
                    "a value's name is a lower-case letter, then letters, digits and _, " <>
                      "at most 32 characters"
                  )
                ]

              type not in @value_types ->
                [problem(slot_path, "the type must be one of " <> Enum.join(@value_types, ", "))]

              true ->
                []
            end
          end)

        {:ok, _other} ->
          [problem(path <> "/values", "expected an object of name to type")]
      end
  end

  defp check_top(:data, _data, path, _slots), do: [problem(path, "expected an object")]
  defp check_top(:node, node, path, slots), do: check_node(node, path, slots)

  defp check_node(%{"type" => type} = node, path, slots) when is_map_key(@nodes, type) do
    %{fields: fields, required: required} = spec = @nodes[type]

    unknown_keys(node, ["type" | Map.keys(fields)], path) ++
      required(node, required, path) ++
      conflicts(node, Map.get(spec, :conflicts, []), path) ++
      needs(node, Map.get(spec, :needs, []), path) ++
      Enum.flat_map(fields, fn {key, kind} ->
        if Map.has_key?(node, key),
          do: check_field(kind, node[key], path <> "/" <> key, slots),
          else: []
      end) ++
      default_tab(node, path)
  end

  defp check_node(%{"type" => type}, path, _slots),
    do: [
      problem(
        path <> "/type",
        "unknown node type #{inspect(type)}; the types are " <> Enum.join(node_types(), ", ")
      )
    ]

  defp check_node(%{}, path, _slots), do: [problem(path, "a node needs a type")]
  defp check_node(_node, path, _slots), do: [problem(path, "expected a node, an object")]

  defp check_field(:nodes, children, path, slots) when is_list(children) do
    if length(children) > @max_children do
      [problem(path, "at most #{@max_children} children are allowed")]
    else
      children
      |> Enum.with_index()
      |> Enum.flat_map(fn {child, i} -> check_node(child, "#{path}/#{i}", slots) end)
    end
  end

  defp check_field(:nodes, _children, path, _slots),
    do: [problem(path, "expected a list of nodes")]

  defp check_field({:value, types}, %{"$value" => name} = binding, path, slots) do
    values = slots.values

    cond do
      map_size(binding) != 1 ->
        [problem(path, "a binding has $value alone")]

      not is_binary(name) ->
        [problem(path <> "/$value", "expected the name of a declared value")]

      not Map.has_key?(values, name) ->
        [problem(path <> "/$value", "unknown value #{inspect(name)}#{choices(values)}")]

      values[name] not in types ->
        [
          problem(
            path <> "/$value",
            "the value #{name} is #{article(values[name])}, and this takes " <>
              Enum.map_join(types, " or ", &article/1)
          )
        ]

      true ->
        []
    end
  end

  # A number may be the latest point of a series.
  defp check_field({:value, types}, %{"$series" => _} = binding, path, slots) do
    if "number" in types,
      do: check_field(:series, binding, path, slots),
      else: [
        problem(path, "this takes #{Enum.map_join(types, " or ", &article/1)}, not a series")
      ]
  end

  defp check_field({:value, types}, value, path, _slots) do
    if Enum.any?(types, &literal?(value, &1)),
      do: [],
      else: [
        problem(
          path,
          "expected #{Enum.map_join(types, " or ", &article/1)}, or a binding such as " <>
            ~s({"$value": "name"}) <> ", got #{describe(value)}"
        )
      ]
  end

  defp check_field({:text, max}, value, path, _slots), do: text(value, max, path)

  defp check_field({:line, _max}, %{"$value" => _} = binding, path, slots),
    do: check_field({:value, ~w(string)}, binding, path, slots)

  defp check_field({:line, max}, value, path, _slots) do
    case text(value, max, path) do
      [] -> blank_line(value, path)
      problems -> problems
    end
  end

  defp check_field(:image, %{"$value" => _} = binding, path, slots),
    do: check_field({:value, ~w(string)}, binding, path, slots)

  defp check_field(:image, value, path, _slots) do
    if Images.name?(value),
      do: [],
      else: [
        problem(
          path,
          "expected an image's name, such as radar.png (a lower-case word with the " <>
            "extension png, jpg, jpeg, webp or gif), or a binding such as " <>
            ~s({"$value": "picture"})
        )
      ]
  end

  defp check_field({:enum, choices}, value, path, _slots), do: enum(value, choices, path)
  defp check_field(:duration, value, path, slots), do: check_top(:duration, value, path, slots)

  defp check_field(:series, %{"$series" => name} = binding, path, slots)
       when map_size(binding) == 1 do
    series_name(name, path <> "/$series", slots)
  end

  defp check_field(:series, _binding, path, _slots),
    do: [
      problem(path, ~s(expected a binding to a declared series, such as {"$series": "weight"}))
    ]

  defp check_field(:delta, %{"series" => name, "over" => over} = delta, path, slots) do
    unknown_keys(delta, ["series", "over"], path) ++
      series_name(name, path <> "/series", slots) ++
      check_top(:duration, over, path <> "/over", slots)
  end

  defp check_field(:delta, %{"series" => _} = delta, path, _slots),
    do: required(delta, ["over"], path)

  defp check_field(:delta, value, path, slots),
    do: check_field({:value, ~w(number)}, value, path, slots)

  defp check_field(:chart_series, list, path, slots)
       when is_list(list) and list != [] and length(list) <= @max_chart_series do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{"series" => name} = item, i} ->
        item_path = "#{path}/#{i}"

        unknown_keys(item, ["series", "label", "line", "points"], item_path) ++
          series_name(name, item_path <> "/series", slots) ++
          if(Map.has_key?(item, "label"),
            do: text(item["label"], 40, item_path <> "/label"),
            else: []
          ) ++
          if(Map.has_key?(item, "line"),
            do: enum(item["line"], ~w(solid dashed), item_path <> "/line"),
            else: []
          ) ++
          if(Map.has_key?(item, "points") and not is_boolean(item["points"]),
            do: [problem(item_path <> "/points", "expected true or false")],
            else: []
          )

      {_item, i} ->
        [problem("#{path}/#{i}", ~s(expected {"series": a declared series, "label": text}))]
    end)
  end

  defp check_field(:chart_series, _list, path, _slots),
    do: [problem(path, "expected a list of 1 to #{@max_chart_series} series")]

  defp check_field(:references, list, path, slots) when is_list(list) and length(list) <= 4 do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{"value" => value} = item, i} ->
        item_path = "#{path}/#{i}"

        unknown_keys(item, ["value", "label"], item_path) ++
          check_field({:value, ~w(number)}, value, item_path <> "/value", slots) ++
          if(Map.has_key?(item, "label"),
            do: text(item["label"], 40, item_path <> "/label"),
            else: []
          )

      {_item, i} ->
        [problem("#{path}/#{i}", ~s(expected {"value": a number, "label": text}))]
    end)
  end

  defp check_field(:references, _list, path, _slots),
    do: [problem(path, "expected a list of at most 4 lines")]

  defp check_field(:axis, %{} = axis, path, slots) do
    unknown_keys(axis, ["min", "max", "unit"], path) ++
      Enum.flat_map(["min", "max"], fn key ->
        if Map.has_key?(axis, key),
          do: check_field({:value, ~w(number)}, axis[key], path <> "/" <> key, slots),
          else: []
      end) ++
      if(Map.has_key?(axis, "unit"), do: text(axis["unit"], 16, path <> "/unit"), else: [])
  end

  defp check_field(:axis, _axis, path, _slots),
    do: [problem(path, ~s(expected {"min": a number, "max": a number, "unit": text}))]

  defp check_field(:bucket, %{} = bucket, path, slots) do
    unknown_keys(bucket, ["every", "op"], path) ++
      required(bucket, ["every", "op"], path) ++
      if(Map.has_key?(bucket, "every"),
        do: bucket_every(bucket["every"], path <> "/every", slots),
        else: []
      ) ++
      if(Map.has_key?(bucket, "op"),
        do: enum(bucket["op"], Bucket.ops(), path <> "/op"),
        else: []
      )
  end

  defp check_field(:bucket, _bucket, path, _slots),
    do: [problem(path, ~s(expected {"every": a length of time such as 1d, "op": "sum"}))]

  defp check_field({:integer, min, max}, value, path, _slots) do
    if is_integer(value) and value in min..max,
      do: [],
      else: [problem(path, "expected a whole number from #{min} to #{max}")]
  end

  defp check_field(:currency, value, path, _slots) do
    if is_binary(value) and Regex.match?(@currency, value),
      do: [],
      else: [problem(path, "expected an ISO 4217 code such as GBP")]
  end

  defp check_field(:tones, %{} = tones, path, _slots) do
    if map_size(tones) > 20 do
      [problem(path, "at most 20 tones are allowed")]
    else
      Enum.flat_map(tones, fn {value, tone} ->
        text(value, 60, path) ++ enum(tone, @tones, path <> "/" <> value)
      end)
    end
  end

  defp check_field(:tones, _tones, path, _slots),
    do: [problem(path, "expected an object of value to tone")]

  defp check_field(:thresholds, list, path, _slots) when is_list(list) and length(list) <= 5 do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{"at" => at, "tone" => tone} = item, i} when is_number(at) and at >= 0 and at <= 10 ->
        unknown_keys(item, ["at", "tone"], "#{path}/#{i}") ++
          enum(tone, @tones, "#{path}/#{i}/tone")

      {_item, i} ->
        [
          problem(
            "#{path}/#{i}",
            ~s(expected {"at": a fraction of max from 0 to 10, "tone": a tone})
          )
        ]
    end)
  end

  defp check_field(:thresholds, _list, path, _slots),
    do: [problem(path, "expected a list of at most 5 thresholds")]

  defp check_field(:marks, list, path, slots) when is_list(list) and length(list) <= @max_marks do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{"at" => at} = item, i} ->
        item_path = "#{path}/#{i}"

        unknown_keys(item, ["at", "label"], item_path) ++
          check_field({:value, ~w(number)}, at, item_path <> "/at", slots) ++
          if(Map.has_key?(item, "label"),
            do: text(item["label"], 24, item_path <> "/label"),
            else: []
          )

      {_item, i} ->
        [problem("#{path}/#{i}", ~s(expected {"at": a number or a binding, "label": text}))]
    end)
  end

  defp check_field(:marks, _list, path, _slots),
    do: [problem(path, "expected a list of at most #{@max_marks} marks")]

  defp check_field(:segments, list, path, slots)
       when is_list(list) and list != [] and length(list) <= @max_segments do
    last = length(list) - 1

    items =
      list
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {%{"tone" => tone} = item, i} ->
          item_path = "#{path}/#{i}"

          unknown_keys(item, ["to", "tone"], item_path) ++
            enum(tone, @tones, item_path <> "/tone") ++
            cond do
              Map.has_key?(item, "to") ->
                check_field({:value, ~w(number)}, item["to"], item_path <> "/to", slots)

              i == last ->
                []

              true ->
                [problem(item_path <> "/to", "is required on every segment but the last")]
            end

        {_item, i} ->
          [
            problem(
              "#{path}/#{i}",
              ~s(expected {"to": a number or a binding, "tone": a tone})
            )
          ]
      end)

    # Literal boundaries must rise. Bound ones are only known when drawn,
    # and a boundary below the one before it then makes an empty section.
    rising =
      list
      |> Enum.with_index()
      |> Enum.filter(fn {item, _i} -> is_map(item) and is_number(item["to"]) end)
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.flat_map(fn [{a, _}, {b, j}] ->
        if b["to"] > a["to"],
          do: [],
          else: [problem("#{path}/#{j}/to", "each to must be greater than the one before it")]
      end)

    items ++ rising
  end

  defp check_field(:segments, _list, path, _slots),
    do: [problem(path, "expected a list of 1 to #{@max_segments} segments")]

  defp check_field(:tabs, tabs, path, slots)
       when is_list(tabs) and length(tabs) in @min_tabs..@max_tabs//1 do
    items =
      tabs
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {%{} = tab, i} ->
          tab_path = "#{path}/#{i}"

          unknown_keys(tab, ["label", "body"], tab_path) ++
            required(tab, ["label", "body"], tab_path) ++
            if(Map.has_key?(tab, "label"),
              do: tab_label(tab["label"], tab_path <> "/label"),
              else: []
            ) ++
            if(Map.has_key?(tab, "body"),
              do: check_node(tab["body"], tab_path <> "/body", slots),
              else: []
            )

        {_tab, i} ->
          [problem("#{path}/#{i}", ~s(expected a tab, {"label": text, "body": a node}))]
      end)

    # The device remembers a tab by its label, so no two may share one.
    repeats =
      tabs
      |> Enum.with_index()
      |> Enum.filter(fn {tab, _i} -> is_map(tab) and is_binary(tab["label"]) end)
      |> Enum.group_by(fn {tab, _i} -> tab["label"] |> String.trim() |> String.downcase() end)
      |> Enum.flat_map(fn {_key, [_first | rest]} -> rest end)
      |> Enum.sort_by(&elem(&1, 1))
      |> Enum.map(fn {_tab, i} ->
        problem("#{path}/#{i}/label", "each tab needs a label of its own")
      end)

    items ++ repeats
  end

  defp check_field(:tabs, _tabs, path, _slots),
    do: [
      problem(
        path,
        "expected a list of #{@min_tabs} to #{@max_tabs} tabs, each " <>
          ~s({"label": text, "body": a node})
      )
    ]

  defp check_field(:items, %{"$value" => _} = binding, path, slots),
    do: check_field({:value, ~w(items)}, binding, path, slots)

  defp check_field(:items, list, path, _slots) when is_list(list), do: items_problems(list, path)

  defp check_field(:items, _value, path, _slots),
    do: [
      problem(
        path,
        ~s(expected a binding to an items value, such as {"$value": "off_pace"}, or a list of items)
      )
    ]

  defp tab_label(label, path) do
    case text(label, @max_tab_label, path) do
      [] ->
        if String.trim(label) == "",
          do: [problem(path, "a tab's label cannot be blank")],
          else: []

      problems ->
        problems
    end
  end

  # A tabs node's default names one of its tabs.
  defp default_tab(%{"type" => "tabs", "default" => default, "tabs" => tabs}, path)
       when default in 0..(@max_tabs - 1)//1 and is_list(tabs) and
              length(tabs) in @min_tabs..@max_tabs//1 and default >= length(tabs) do
    [
      problem(
        path <> "/default",
        "there are #{length(tabs)} tabs, so default is from 0 to #{length(tabs) - 1}"
      )
    ]
  end

  defp default_tab(_node, _path), do: []

  defp bucket_every(every, path, slots) do
    cond do
      check_top(:duration, every, path, slots) != [] ->
        check_top(:duration, every, path, slots)

      Bucket.every?(every) ->
        []

      true ->
        [
          problem(
            path,
            "a bucket of seconds, minutes or hours must divide a day evenly, such as 15m, " <>
              "1h or 6h; use days (1d) or weeks (1w) for longer"
          )
        ]
    end
  end

  # A line of text: no control characters, at most `max` characters.
  defp text(value, max, path) do
    cond do
      not is_binary(value) ->
        [problem(path, "expected text")]

      String.length(value) > max ->
        [problem(path, "at most #{max} characters are allowed")]

      String.match?(value, @not_in_line) ->
        [problem(path, "a line of text cannot hold control characters or line breaks")]

      true ->
        []
    end
  end

  # A line may be empty, which for alt says the picture only decorates,
  # but not only spaces or invisible characters, which a screen reader
  # reads as nothing and the needs of `alt` would not see as empty.
  defp blank_line(value, path) do
    if value != "" and blank?(value),
      do: [
        problem(
          path,
          "this cannot be only spaces or invisible characters; give the words, or \"\""
        )
      ],
      else: []
  end

  @doc """
  Whether `text` shows nothing: it is empty, or holds only spaces,
  invisible characters (U+200B, U+FEFF and the other format characters)
  and characters drawn blank (U+2800, U+3164 and the like).
  """
  def blank?(text) when is_binary(text), do: Regex.match?(@blank, text)

  defp enum(value, choices, path) do
    if value in choices,
      do: [],
      else: [problem(path, "expected one of " <> Enum.join(choices, ", "))]
  end

  defp unknown_keys(map, allowed, path) do
    for key <- Map.keys(map), key not in allowed do
      problem(
        path <> "/" <> to_string(key),
        "unknown key #{inspect(key)}; allowed here: " <> Enum.join(Enum.sort(allowed), ", ")
      )
    end
  end

  defp conflicts(node, pairs, path) do
    for {a, b, why} <- pairs, Map.has_key?(node, a), Map.has_key?(node, b) do
      problem(path <> "/" <> b, "#{b} cannot be given with #{a}: #{why}")
    end
  end

  defp needs(node, rules, path) do
    for {key, value, other, allowed, why} <- rules,
        node[key] == value,
        node[other] not in allowed do
      problem(
        path <> "/" <> other,
        "#{key} #{Jason.encode!(value)} needs #{other} " <>
          Enum.join(allowed, " or ") <> ": #{why}"
      )
    end
  end

  defp required(map, keys, path) do
    for key <- keys, not Map.has_key?(map, key), do: problem(path <> "/" <> key, "is required")
  end

  defp series_name(name, path, slots) do
    cond do
      not is_binary(name) ->
        [problem(path, "expected the name of a declared series")]

      Map.has_key?(slots.series, name) ->
        []

      true ->
        [problem(path, "unknown series #{inspect(name)}#{choices(slots.series)}")]
    end
  end

  defp check_series_declared(%{} = series, path) when map_size(series) > @max_series,
    do: [problem(path, "at most #{@max_series} series may be declared")]

  defp check_series_declared(%{} = series, path) do
    Enum.flat_map(series, fn {name, about} ->
      item_path = path <> "/" <> name

      cond do
        not Regex.match?(@slot, name) ->
          [
            problem(
              item_path,
              "a series' name is a lower-case letter, then letters, digits and _, " <>
                "at most 32 characters"
            )
          ]

        not is_map(about) ->
          [problem(item_path, ~s(expected an object such as {"unit": "kg"}))]

        true ->
          unknown_keys(about, ["unit", "label"], item_path) ++
            if(Map.has_key?(about, "unit"),
              do: text(about["unit"], 16, item_path <> "/unit"),
              else: []
            ) ++
            if(Map.has_key?(about, "label"),
              do: text(about["label"], 40, item_path <> "/label"),
              else: []
            )
      end
    end)
  end

  defp check_series_declared(_series, path),
    do: [problem(path, ~s(expected an object of name to {"unit": text, "label": text}))]

  @doc """
  How many nodes `node` holds, itself included: the children of a stack
  or row and the body of each tab count, as `validate/2` counts them.
  """
  def count_nodes(%{"type" => _} = node) do
    1 + (node |> children() |> Enum.map(&count_nodes/1) |> Enum.sum())
  end

  def count_nodes(_node), do: 0

  defp depth(%{"type" => _} = node) do
    1 + (node |> children() |> Enum.map(&depth/1) |> Enum.max(fn -> 0 end))
  end

  defp depth(_node), do: 0

  defp children(%{"children" => children}) when is_list(children), do: children

  defp children(%{"type" => "tabs", "tabs" => tabs}) when is_list(tabs),
    do: for(%{"body" => body} <- tabs, do: body)

  defp children(_node), do: []

  defp problem(path, message), do: %{path: path, message: message}

  defp article("instant"), do: "an instant"
  defp article("items"), do: "a list of items"
  defp article(type), do: "a " <> type

  defp describe(value) when is_binary(value), do: "text"
  defp describe(value) when is_number(value), do: "a number"
  defp describe(value) when is_boolean(value), do: "true or false"
  defp describe(nil), do: "null"
  defp describe(value) when is_list(value), do: "a list"
  defp describe(value) when is_map(value), do: "an object"

  # Lists of items ---------------------------------------------------------

  @item_keys ~w(label value tone note)

  @doc """
  The problems with a list of items, the value type `items`: at most
  #{@max_items} objects, each with a `label` (a line of at most 40
  characters that is not blank) and a `value` (a number no further than
  10^15 from 0), and optionally a `tone` and a `note` (a line of at most
  80 characters). Nothing else may be in an item. `[]` is a list with no
  items, which a bars node shows as its empty text. At most 20 problems
  are given.
  """
  def items_problems(list, path) when is_list(list) do
    if length(list) > @max_items do
      [problem(path, "at most #{@max_items} items are allowed")]
    else
      list
      |> Enum.with_index()
      |> Enum.flat_map(fn {item, i} -> item_problems(item, "#{path}/#{i}") end)
      |> Enum.take(20)
    end
  end

  def items_problems(value, path),
    do: [
      problem(
        path,
        ~s(expected a list of items such as [{"label": "Protein", "value": 0.41}], got ) <>
          describe(value)
      )
    ]

  defp item_problems(%{} = item, path) do
    unknown_keys(item, @item_keys, path) ++
      required(item, ["label", "value"], path) ++
      if(Map.has_key?(item, "label"),
        do: label_problems(item["label"], path <> "/label"),
        else: []
      ) ++
      if(Map.has_key?(item, "value"), do: item_value(item["value"], path <> "/value"), else: []) ++
      if(Map.has_key?(item, "tone"), do: enum(item["tone"], @tones, path <> "/tone"), else: []) ++
      if(Map.has_key?(item, "note"), do: text(item["note"], 80, path <> "/note"), else: [])
  end

  defp item_problems(_item, path),
    do: [
      problem(path, ~s(expected an item, {"label": text, "value": a number, "tone": a tone}))
    ]

  defp label_problems(label, path) do
    case text(label, 40, path) do
      [] ->
        if String.trim(label) == "",
          do: [problem(path, "a label cannot be blank")],
          else: []

      problems ->
        problems
    end
  end

  defp item_value(value, path) do
    cond do
      not is_number(value) -> [problem(path, "expected a number, got #{describe(value)}")]
      abs(value) > @max_item_value -> [problem(path, "a value must be within 10^15 of 0")]
      true -> []
    end
  end

  # The JSON Schema --------------------------------------------------------

  @doc """
  The JSON Schema of a spec, made from the same table as the checks. The
  checks also count the nodes and their depth, which the schema cannot.
  """
  def json_schema do
    %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["title", "body"],
      "properties" => %{
        "title" => schema({:text, 80}),
        "description" => schema({:text, 280}),
        "icon" => schema({:enum, @icons}),
        "size" =>
          Map.put(
            schema({:enum, ~w(half full)}),
            "description",
            "The width it takes. half by default."
          ),
        "tz" => %{
          "type" => "string",
          "description" => "The IANA time zone its days are counted in, such as Europe/London."
        },
        "stale_after" => %{
          "type" => "string",
          "pattern" => "^[1-9][0-9]{0,3}[smhdw]$",
          "description" =>
            "How long the data stays fresh, such as 2h. After that the card shows as stale."
        },
        "data" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "values" => %{
              "type" => "object",
              "maxProperties" => @max_slots,
              "propertyNames" => %{"pattern" => "^[a-z][a-z0-9_]{0,31}$"},
              "additionalProperties" => %{"enum" => @value_types},
              "description" => "The values the widget holds, by name, with their types."
            },
            "series" => %{
              "type" => "object",
              "maxProperties" => @max_series,
              "propertyNames" => %{"pattern" => "^[a-z][a-z0-9_]{0,31}$"},
              "additionalProperties" => %{
                "type" => "object",
                "additionalProperties" => false,
                "properties" => %{
                  "unit" => schema({:text, 16}),
                  "label" => schema({:text, 40})
                }
              },
              "description" =>
                "The series of points over time the widget holds, by name, such as " <>
                  ~s({"weight": {"unit": "kg"}}) <>
                  ". Points are given with set_widget_data or append_widget_data."
            }
          }
        },
        "body" => %{"$ref" => "#/$defs/node"}
      },
      "$defs" =>
        %{
          "node" => %{"oneOf" => Enum.map(node_types(), &%{"$ref" => "#/$defs/" <> &1})},
          "binding" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["$value"],
            "properties" => %{"$value" => %{"type" => "string"}}
          },
          "series_binding" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["$series"],
            "properties" => %{"$series" => %{"type" => "string"}}
          }
        }
        |> Map.merge(Map.new(@nodes, fn {type, node} -> {type, node_schema(type, node)} end))
    }
  end

  @doc "The JSON Schema of the points given to set_widget_data and append_widget_data."
  def points_schema do
    %{
      "type" => "object",
      "description" =>
        "Points by series name, each series one the spec declares. A point's t is a date " <>
          "(2026-12-11, the start of that day in the widget's time zone) or an instant with " <>
          "an offset; v is a number. A point at a time the series already has replaces it.",
      "additionalProperties" => %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["t", "v"],
          "properties" => %{"t" => %{"type" => "string"}, "v" => %{"type" => "number"}}
        }
      }
    }
  end

  @doc "The JSON Schema of the values given to set_widget_data."
  def values_schema do
    scalar_values_schema()
    |> Map.update!("description", fn text ->
      text <>
        " An items value is a list of at most #{@max_items} items, each " <>
        ~s({"label": text, "value": a number, "tone": a tone, "note": text}) <>
        "; [] is a list with none."
    end)
    |> Map.put("additionalProperties", %{
      "anyOf" => [%{"type" => ["number", "string", "boolean", "null"]}, items_schema()]
    })
  end

  @doc """
  The JSON Schema of an items value: a list of labelled figures, such as
  the bars of a bars node.
  """
  def items_schema do
    %{
      "type" => "array",
      "maxItems" => @max_items,
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["label", "value"],
        "properties" => %{
          "label" => %{"type" => "string", "maxLength" => 40, "description" => "Not blank."},
          "value" => %{
            "type" => "number",
            "minimum" => -@max_item_value,
            "maximum" => @max_item_value
          },
          "tone" => %{"enum" => @tones},
          "note" => %{
            "type" => "string",
            "maxLength" => 80,
            "description" => "A short line shown beside the figure, such as 41 of 100 g."
          }
        }
      }
    }
  end

  defp scalar_values_schema do
    %{
      "type" => "object",
      "description" =>
        "Values by name, each of the type the spec declares: number, string (at most " <>
          "#{@max_string} characters), boolean, instant (ISO 8601 with an offset) or " <>
          "markdown (at most #{@max_markdown} characters). null removes a value.",
      "additionalProperties" => %{"type" => ["number", "string", "boolean", "null"]}
    }
  end

  defp node_schema(type, %{fields: fields, required: required, doc: doc} = node) do
    schema = %{
      "type" => "object",
      "description" => doc,
      "additionalProperties" => false,
      "required" => ["type" | required],
      "properties" =>
        fields
        |> Map.new(fn {key, kind} -> {key, schema(kind)} end)
        |> Map.put("type", %{"const" => type})
    }

    rules =
      Enum.map(Map.get(node, :conflicts, []), fn {a, b, _why} ->
        %{"not" => %{"required" => [a, b]}}
      end) ++
        Enum.map(Map.get(node, :needs, []), fn {key, value, other, allowed, _why} ->
          %{
            "if" => %{"required" => [key], "properties" => %{key => %{"const" => value}}},
            "then" => %{"required" => [other], "properties" => %{other => %{"enum" => allowed}}}
          }
        end)

    if rules == [], do: schema, else: Map.put(schema, "allOf", rules)
  end

  defp schema(:nodes),
    do: %{"type" => "array", "maxItems" => @max_children, "items" => %{"$ref" => "#/$defs/node"}}

  defp schema({:value, types}) do
    series = if "number" in types, do: [%{"$ref" => "#/$defs/series_binding"}], else: []

    %{
      "anyOf" => Enum.map(types, &literal_schema/1) ++ [%{"$ref" => "#/$defs/binding"} | series]
    }
  end

  defp schema(:duration),
    do: %{"type" => "string", "pattern" => "^[1-9][0-9]{0,3}[smhdw]$"}

  defp schema(:series), do: %{"$ref" => "#/$defs/series_binding"}

  defp schema(:delta) do
    %{
      "anyOf" => [
        schema({:value, ~w(number)}),
        %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["series", "over"],
          "properties" => %{"series" => %{"type" => "string"}, "over" => schema(:duration)},
          "description" => "The change in a series since its point nearest that long ago."
        }
      ]
    }
  end

  defp schema(:chart_series) do
    %{
      "type" => "array",
      "minItems" => 1,
      "maxItems" => @max_chart_series,
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["series"],
        "properties" => %{
          "series" => %{"type" => "string", "description" => "A declared series."},
          "label" => schema({:text, 40}),
          "line" => schema({:enum, ~w(solid dashed)}),
          "points" => %{
            "type" => "boolean",
            "description" =>
              "true draws a dot at each point of this series on a line or area chart (default " <>
                "false). Dots are left out of a series with more than #{@max_marker_points} " <>
                "points showing, and have no effect on bars."
          }
        }
      }
    }
  end

  defp schema(:references) do
    %{
      "type" => "array",
      "maxItems" => 4,
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["value"],
        "properties" => %{"value" => schema({:value, ~w(number)}), "label" => schema({:text, 40})}
      }
    }
  end

  defp schema(:axis) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "min" => schema({:value, ~w(number)}),
        "max" => schema({:value, ~w(number)}),
        "unit" => schema({:text, 16})
      }
    }
  end

  defp schema(:bucket) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["every", "op"],
      "description" =>
        "Gather the points into periods of the clock in the widget's tz and draw one " <>
          "figure for each, such as daily totals of meal entries: " <>
          ~s({"every": "1d", "op": "sum"}) <>
          ". every is a length of time: days (1d) and weeks (1w, from Monday) run from " <>
          "midnight to midnight, and seconds, minutes or hours must divide a day (15m, 1h, " <>
          "6h). op is sum, avg, min, max, last (the latest reading) or count (how many).",
      "properties" => %{
        "every" => schema(:duration),
        "op" => %{"enum" => Bucket.ops()}
      }
    }
  end

  # A line of text, as `text/3` checks it: no control characters.
  defp schema({:text, max}),
    do: %{
      "type" => "string",
      "maxLength" => max,
      "pattern" => "^[^\\u0000-\\u001F\\u007F-\\u009F\\u2028\\u2029]*$"
    }

  defp schema({:line, max}),
    do: %{"anyOf" => [schema({:text, max}), %{"$ref" => "#/$defs/binding"}]}

  defp schema(:image) do
    %{
      "anyOf" => [
        %{"type" => "string", "pattern" => Images.name_pattern()},
        %{"$ref" => "#/$defs/binding"}
      ],
      "description" =>
        "The name of an image the widget holds, such as radar.png, or a binding to a " <>
          "string value holding one."
    }
  end

  defp schema({:enum, choices}), do: %{"enum" => choices}

  defp schema({:integer, min, max}),
    do: %{"type" => "integer", "minimum" => min, "maximum" => max}

  defp schema(:currency), do: %{"type" => "string", "pattern" => "^[A-Z]{3}$"}

  defp schema(:tones),
    do: %{
      "type" => "object",
      "maxProperties" => 20,
      "additionalProperties" => %{"enum" => @tones}
    }

  defp schema(:thresholds) do
    %{
      "type" => "array",
      "maxItems" => 5,
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["at", "tone"],
        "properties" => %{
          "at" => %{"type" => "number", "minimum" => 0, "maximum" => 10},
          "tone" => %{"enum" => @tones}
        }
      }
    }
  end

  defp schema(:marks) do
    %{
      "type" => "array",
      "maxItems" => @max_marks,
      "description" =>
        "Ticks on the bar at values, each with a short label, such as " <>
          ~s([{"at": {"$value": "target"}, "label": "Target"}]) <>
          ". They follow the data, so a mark bound to a value moves with it.",
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["at"],
        "properties" => %{"at" => schema({:value, ~w(number)}), "label" => schema({:text, 24})}
      }
    }
  end

  defp schema(:segments) do
    %{
      "type" => "array",
      "minItems" => 1,
      "maxItems" => @max_segments,
      "description" =>
        "The filled part coloured by section, in order: 0 to the first to in the first " <>
          "tone, on to the next to in the next, and past the last to in the last tone. " <>
          "Every segment but the last needs to, and literal values must rise. Such as " <>
          ~s([{"to": {"$value": "target"}, "tone": "ok"}, {"to": {"$value": "standard"}, ) <>
          ~s("tone": "warn"}, {"tone": "bad"}]) <> ".",
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["tone"],
        "properties" => %{"to" => schema({:value, ~w(number)}), "tone" => %{"enum" => @tones}}
      }
    }
  end

  defp schema(:tabs) do
    %{
      "type" => "array",
      "minItems" => @min_tabs,
      "maxItems" => @max_tabs,
      "description" =>
        "The tabs in order, each a label and the node shown while it is chosen. Labels " <>
          "are not blank and differ from one another.",
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["label", "body"],
        "properties" => %{
          "label" => %{"type" => "string", "minLength" => 1, "maxLength" => @max_tab_label},
          "body" => %{"$ref" => "#/$defs/node"}
        }
      }
    }
  end

  defp schema(:items) do
    %{
      "anyOf" => [items_schema(), %{"$ref" => "#/$defs/binding"}],
      "description" =>
        "The items to draw: a binding to an items value, such as " <>
          ~s({"$value": "off_pace"}) <> ", or a literal list."
    }
  end

  defp literal_schema("number"), do: %{"type" => "number"}
  defp literal_schema("string"), do: %{"type" => "string", "maxLength" => @max_string}
  defp literal_schema("boolean"), do: %{"type" => "boolean"}
  defp literal_schema("instant"), do: %{"type" => "string", "format" => "date-time"}

  defp literal_schema("markdown"),
    do: %{"type" => "string", "maxLength" => @max_markdown}
end
