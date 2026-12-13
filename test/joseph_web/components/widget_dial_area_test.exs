defmodule JosephWeb.WidgetDialAreaTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias JosephWeb.{WidgetChart, WidgetComponents}

  @now ~U[2026-12-13 15:00:00Z]

  defp draw(node, values, series \\ %{}, zone \\ "Europe/London") do
    data = %{
      values: values,
      series: series,
      declared: %{
        "meals" => %{"unit" => "kcal", "label" => "Meals"},
        "snacks" => %{"unit" => "kcal", "label" => "Snacks"}
      },
      now: @now,
      zone: zone
    }

    render_component(&WidgetComponents.widget_node/1, node: node, data: data, id: "w")
    |> LazyHTML.from_fragment()
  end

  defp attr(html, selector, name),
    do: html |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp text(html, selector),
    do: html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  @ring %{
    "type" => "progress",
    "style" => "ring",
    "label" => "Calories today",
    "value" => %{"$value" => "eaten"},
    "max" => %{"$value" => "standard"},
    "format" => "integer",
    "unit" => "kcal",
    "marks" => [
      %{"at" => %{"$value" => "target"}, "label" => "Target"},
      %{"at" => %{"$value" => "standard"}, "label" => "Standard"}
    ],
    "segments" => [
      %{"to" => %{"$value" => "target"}, "tone" => "ok"},
      %{"to" => %{"$value" => "standard"}, "tone" => "warn"},
      %{"tone" => "bad"}
    ]
  }

  defp eaten(node, n), do: draw(node, %{"eaten" => n, "target" => 1830, "standard" => 2424})

  describe "a ring" do
    test "is a meter with the same words, marks and sections as the bar" do
      html = eaten(@ring, 2100)

      assert attr(html, "#w", "data-style") == ["ring"]
      assert attr(html, "#w-bar", "role") == ["meter"]
      assert attr(html, "#w-bar", "aria-labelledby") == ["w-label"]
      assert attr(html, "#w-bar", "aria-valuenow") == ["2100"]
      assert attr(html, "#w-bar", "aria-valuemax") == ["2424"]

      assert attr(html, "#w-bar", "aria-valuetext") == [
               "2,100 of 2,424 kcal; Target 1,830 kcal, Standard 2,424 kcal; " <>
                 "270 kcal over Target, 324 kcal under Standard"
             ]

      assert attr(html, "#w-bar svg", "viewBox") == ["0 0 120 120"]
      assert attr(html, "#w-bar svg", "aria-hidden") == ["true"]
      assert attr(html, "#w-section-0", "data-tone") == ["ok"]
      assert attr(html, "#w-section-1", "data-tone") == ["warn"]
      assert count(html, ".widget-dial-fill") == 2
      assert count(html, ".widget-dial-tick") == 2
      assert text(html, ".widget-dial-share") == "87%"
      assert text(html, "#w-figure") == "2,100 of 2,424 kcal"
      assert text(html, "#w-mark-0") =~ "Target"
      assert text(html, "#w-mark-0") =~ "1,830 kcal"
      assert text(html, "#w-position") == "270 kcal over Target, 324 kcal under Standard"
    end

    test "each section's arc starts where the one before ended, with a gap" do
      html = eaten(@ring, 2100)
      [first] = attr(html, "#w-section-0", "d")
      [second] = attr(html, "#w-section-1", "d")

      # The ring starts at the top (60, 10) and runs clockwise.
      assert String.starts_with?(first, "M60.0 10.0 ")
      refute String.starts_with?(second, "M60.0 10.0 ")
    end

    test "past twice max the dial is full and its end is dashed" do
      node = Map.drop(@ring, ["marks", "segments"])
      html = draw(node, %{"eaten" => 5000, "standard" => 2000})

      assert attr(html, "#w-bar", "data-clipped") != []
      assert attr(html, "#w-section-end", "data-clip") != []
      assert text(html, ".widget-dial-share") == "250%"
      # Past max there is a tick at max, listed with the marks.
      assert text(html, "#w-mark-max") =~ "Max"
    end

    test "with no figure yet it says so" do
      html = draw(@ring, %{})
      assert text(html, "#w-figure") == "No figure yet"
      assert text(html, ".widget-dial-share") == "–"
      assert count(html, ".widget-dial-fill") == 0
    end
  end

  test "a gauge is an open arc of the same meter" do
    html = eaten(Map.put(@ring, "style", "gauge"), 900)

    assert attr(html, "#w", "data-style") == ["gauge"]
    assert attr(html, "#w-bar svg", "viewBox") == ["0 0 120 100"]
    assert attr(html, "#w-bar", "role") == ["meter"]
    [track] = attr(html, ".widget-dial-track", "d")
    # From the lower left, round over the top to the lower right.
    assert String.starts_with?(track, "M16.7 85.0 ")
    assert String.ends_with?(track, "103.3 85.0")
    assert text(html, "#w-position") == "930 kcal under Target"
  end

  describe "an area chart" do
    @points %{
      "meals" => [
        {~U[2026-12-10 12:00:00Z], 1800},
        {~U[2026-12-11 12:00:00Z], 2100},
        {~U[2026-12-12 12:00:00Z], 1950}
      ],
      "snacks" => [{~U[2026-12-10 12:00:00Z], 200}, {~U[2026-12-12 12:00:00Z], 350}]
    }

    test "fills each line down to zero, under the line" do
      html =
        draw(
          %{"type" => "chart", "kind" => "area", "series" => [%{"series" => "meals"}]},
          %{},
          @points
        )

      assert attr(html, "#w", "data-kind") == ["area"]
      [area] = attr(html, "#w path.widget-chart-area", "d")
      assert String.ends_with?(area, "Z")
      # The y axis starts at zero, so the fill closes along the bottom.
      assert area =~ "L1000.0 1000.0 L0.0 1000.0 Z"
      assert count(html, "#w path.widget-chart-line") == 1
    end

    test "stacked, each band lies on the one before and the summary says so" do
      node = %{
        "type" => "chart",
        "kind" => "area",
        "stack" => true,
        "label" => "Eaten",
        "series" => [%{"series" => "meals"}, %{"series" => "snacks"}]
      }

      html = draw(node, %{}, @points)
      assert count(html, "#w path.widget-chart-area") == 2

      [summary] = attr(html, "#w [role=img]", "aria-label")
      assert summary =~ "Eaten, stacked."
      # The table holds each series' own figures, never the running totals.
      rows = html |> LazyHTML.query("#w table tbody tr") |> Enum.map(&LazyHTML.text/1)
      assert length(rows) == 5
      assert Enum.any?(rows, &(&1 =~ "Snacks" and &1 =~ "350 kcal"))
    end
  end

  describe "a bucketed bar chart" do
    # Meals logged one at a time, with one just either side of midnight
    # UTC, which is midnight in London in winter.
    @meals [
      {~U[2026-12-07 08:00:00Z], 400},
      {~U[2026-12-07 19:00:00Z], 900},
      {~U[2026-12-09 12:30:00Z], 650},
      {~U[2026-12-09 23:59:00Z], 150},
      {~U[2026-12-10 00:01:00Z], 120},
      {~U[2026-12-12 13:00:00Z], 700},
      {~U[2026-12-13 08:00:00Z], 380}
    ]

    @daily %{
      "type" => "chart",
      "kind" => "bar",
      "label" => "Calories a day",
      "window" => "7d",
      "format" => "integer",
      "bucket" => %{"every" => "1d", "op" => "sum"},
      "series" => [%{"series" => "meals"}]
    }

    test "draws one bar a day with a gap for a day with nothing" do
      html = draw(@daily, %{}, %{"meals" => @meals})

      # 7, 9, 10, 12 and 13 December have meals; 8 and 11 have none.
      assert count(html, "#w rect.widget-chart-bar") == 5
      heights = attr(html, "#w rect.widget-chart-bar", "x") |> Enum.map(&String.to_float/1)

      gaps =
        heights
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [a, b] -> Float.round(b - a, 1) end)

      slot = Enum.min(gaps)
      assert Enum.count(gaps, &(&1 > slot * 1.5)) == 2

      rows = html |> LazyHTML.query("#w table tbody tr") |> Enum.map(&LazyHTML.text/1)
      assert length(rows) == 5
      assert Enum.at(rows, 0) =~ "Mon 7 Dec 2026"
      assert Enum.at(rows, 0) =~ "1,300 kcal"
      assert Enum.at(rows, 1) =~ "Wed 9 Dec 2026"
      assert Enum.at(rows, 1) =~ "800 kcal"
      assert Enum.at(rows, 2) =~ "Thu 10 Dec 2026"
      assert text(html, "#w table thead") =~ "Period"

      [summary] = attr(html, "#w [role=img]", "aria-label")

      assert summary ==
               "Calories a day, daily totals, over 7 days. " <>
                 "Meals: from 1,300 kcal to 380 kcal, highest 1,300 kcal."
    end

    test "the table is in a clipped wrapper, never clipped itself" do
      html = draw(@daily, %{}, %{"meals" => @meals})
      assert count(html, "#w div.sr-only > table") == 1

      assert count(html, "#w table.sr-only") == 0
    end

    test "the days follow the widget's zone" do
      in_london = draw(@daily, %{}, %{"meals" => @meals}, "Europe/London")
      in_new_york = draw(@daily, %{}, %{"meals" => @meals}, "America/New_York")

      # 23:59 and 00:01 UTC on 9 and 10 December are both the evening of
      # 9 December in New York.
      ny = in_new_york |> LazyHTML.query("#w table tbody tr") |> Enum.map(&LazyHTML.text/1)
      london = in_london |> LazyHTML.query("#w table tbody tr") |> Enum.map(&LazyHTML.text/1)
      assert Enum.any?(ny, &(&1 =~ "Wed 9 Dec 2026" and &1 =~ "920 kcal"))
      assert Enum.any?(london, &(&1 =~ "Wed 9 Dec 2026" and &1 =~ "800 kcal"))
    end

    test "stacked bars share one column a day" do
      node =
        @daily
        |> Map.put("stack", true)
        |> Map.put("series", [%{"series" => "meals"}, %{"series" => "snacks"}])

      html =
        draw(node, %{}, %{
          "meals" => [{~U[2026-12-12 12:00:00Z], 1000}],
          "snacks" => [{~U[2026-12-12 16:00:00Z], 250}]
        })

      [x1, x2] = attr(html, "#w rect.widget-chart-bar", "x")
      assert x1 == x2
      [y1, y2] = attr(html, "#w rect.widget-chart-bar", "y") |> Enum.map(&String.to_float/1)
      [h1, h2] = attr(html, "#w rect.widget-chart-bar", "height") |> Enum.map(&String.to_float/1)
      # The snacks sit on top of the meals.
      assert_in_delta y2 + h2, y1, 0.2
      assert h1 > h2
    end
  end

  test "a bucketed sparkline shows the latest bucket's figure" do
    node = %{
      "type" => "sparkline",
      "series" => %{"$series" => "meals"},
      "bucket" => %{"every" => "1d", "op" => "sum"},
      "show_last" => true,
      "label" => "Calories"
    }

    html =
      draw(node, %{}, %{
        "meals" => [
          {~U[2026-12-12 12:00:00Z], 600},
          {~U[2026-12-13 08:00:00Z], 300},
          {~U[2026-12-13 12:00:00Z], 500}
        ]
      })

    assert text(html, "#w > span") == "800 kcal"

    assert attr(html, "#w [role=img]", "aria-label") == [
             "Calories, daily totals, latest 800 kcal"
           ]
  end

  describe "the geometry" do
    test "a dial's arc over more than half a turn is two arcs" do
      assert WidgetChart.dial_arc("ring", 0, 0.25) |> String.split("A") |> length() == 2
      assert WidgetChart.dial_arc("ring", 0, 1) |> String.split("A") |> length() == 3
      assert WidgetChart.dial_arc("gauge", 0, 1) |> String.split("A") |> length() == 3
      # A tick at the top crosses the stroke from inside to just outside.
      assert WidgetChart.dial_tick("ring", 0) == {"60.0", "19.0", "60.0", "1.0"}
    end

    test "stacked series are added at every time any of them has a point" do
      series = [
        %{
          index: 1,
          line: "solid",
          points: [{~U[2026-12-01 00:00:00Z], 2}, {~U[2026-12-02 00:00:00Z], 4}]
        },
        %{index: 2, line: "solid", points: [{~U[2026-12-02 00:00:00Z], 1}]}
      ]

      chart = WidgetChart.build(series, kind: "area", stack: true, now: ~U[2026-12-03 00:00:00Z])
      # The axis runs from 0 to 6, round above the top total of 5.
      assert List.first(chart.y_ticks) == {0.0, 6}
      [_meals, snacks] = chart.lines
      # Its band runs from the meals' line (2, then 4) up to 2 and 5.
      assert snacks.area =~ "Z"
      assert snacks.d =~ "L1000.0 166.7"
    end
  end
end
