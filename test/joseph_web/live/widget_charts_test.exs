defmodule JosephWeb.WidgetChartsTest do
  use JosephWeb.ConnCase

  import Phoenix.LiveViewTest

  alias Joseph.Widgets
  alias JosephWeb.WidgetChart

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-charts-#{System.unique_integer([:positive])}")
    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      File.rm_rf!(root)
    end)

    :ok
  end

  defp panel(view) do
    view
    |> element("#widgets-portal")
    |> render()
    |> String.replace(~r{</?template[^>]*>}, "")
    |> LazyHTML.from_fragment()
  end

  defp found?(view, selector), do: view |> panel() |> LazyHTML.query(selector) |> Enum.any?()

  defp text(view, selector),
    do: view |> panel() |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  defp attr(view, selector, name),
    do: view |> panel() |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp day(n), do: Date.utc_today() |> Date.add(-n) |> Date.to_iso8601()

  test "the fitness tracker draws its progress, stat, status and chart", %{conn: conn} do
    {:ok, %{examples: [fitness | _]}} = Joseph.MCP.WidgetTools.run(nil, "widget_schema", %{})
    {:ok, _} = Widgets.create("fitness", Map.put(fitness.spec, "tz", "Etc/UTC"))

    weights =
      for {d, v} <- [{20, 84.1}, {7, 83.0}, {3, 82.8}, {0, 82.4}], do: %{"t" => day(d), "v" => v}

    {:ok, _} =
      Widgets.set_data("fitness", fitness.values,
        series: %{
          "weight" => weights,
          "target" => [%{"t" => day(120), "v" => 86}, %{"t" => day(-78), "v" => 78}]
        }
      )

    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#widgets-toggle") |> render_click()

    # The latest weight, and the change since the point nearest a week before.
    assert text(view, "#widget-fitness-body-1-0") =~ "82.4 kg"
    assert text(view, "#widget-fitness-body-1-0-delta") =~ "down 0.6 kg"
    assert found?(view, ~s(#widget-fitness-body-1-0-delta[data-tone="ok"]))

    chart = "#widget-fitness-body-2"

    assert found?(
             view,
             "#{chart} svg path.widget-chart-line[data-series=\"1\"][data-line=\"solid\"]"
           )

    assert found?(
             view,
             "#{chart} svg path.widget-chart-line[data-series=\"2\"][data-line=\"dashed\"]"
           )

    # The target runs on past today, so it is told, and drawn, as it is
    # where the window's edges cut it: about 84.8 kg 90 days ago and 81.2
    # today, not 78 in 78 days.
    assert [label] = attr(view, "#{chart} [role=img]", "aria-label")

    assert label =~
             ~r/^Chart over 90 days\. Weight: from 84\.1 kg to 82\.4 kg; Target: from 84\.\d kg to 81\.\d kg\.$/

    # The window ends today, whatever the target's last point.
    assert view |> panel() |> LazyHTML.query("#{chart} .widget-chart-x span") |> Enum.count() == 3

    assert text(view, "#{chart} .widget-chart-x span:last-child") ==
             Calendar.strftime(DateTime.utc_now(), "%-d %b")

    assert text(view, "#{chart} .widget-legend") =~ "Target"
    assert text(view, "#{chart} table caption") =~ "the points"

    # The table lists the points in the window: the four weights, and no
    # target point, since both lie outside it.
    assert view |> panel() |> LazyHTML.query("#{chart} table tbody tr") |> Enum.count() == 4
  end

  test "a bar chart has a labelled reference line", %{conn: conn} do
    spec = %{
      "title" => "Calories",
      "data" => %{"values" => %{"aim" => "number"}, "series" => %{"daily" => %{"unit" => "kcal"}}},
      "body" => %{
        "type" => "chart",
        "kind" => "bar",
        "window" => "14d",
        "format" => "integer",
        "series" => [%{"series" => "daily", "label" => "Eaten"}],
        "reference" => [%{"value" => %{"$value" => "aim"}, "label" => "Aim"}]
      }
    }

    {:ok, _} = Widgets.create("calories", spec)

    {:ok, _} =
      Widgets.set_data("calories", %{"aim" => 2300},
        series: %{"daily" => for(d <- 0..2, do: %{"t" => day(d), "v" => 2000 + d * 100})}
      )

    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#widgets-toggle") |> render_click()

    assert view
           |> panel()
           |> LazyHTML.query("#widget-calories-body rect.widget-chart-bar")
           |> Enum.count() == 3

    assert found?(view, "#widget-calories-body line.widget-chart-ref")
    assert text(view, "#widget-calories-body .widget-chart-ref-label") == "Aim"
    assert text(view, "#widget-calories-body .widget-chart-y") =~ "2,000"
  end

  test "a chart with nothing in its window says so", %{conn: conn} do
    spec = %{
      "title" => "Empty",
      "data" => %{"series" => %{"s" => %{}}},
      "body" => %{"type" => "chart", "series" => [%{"series" => "s"}]}
    }

    {:ok, _} = Widgets.create("empty", spec)
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#widgets-toggle") |> render_click()
    assert text(view, "#widget-empty-body") == "No points yet"
  end

  test "dots are drawn for a series that asks for them, and only then", %{conn: conn} do
    spec = fn points ->
      %{
        "title" => "Weight",
        "data" => %{"series" => %{"w" => %{"unit" => "kg"}}},
        "body" => %{
          "type" => "chart",
          "window" => "30d",
          "series" => [%{"series" => "w", "points" => points}]
        }
      }
    end

    {:ok, _} = Widgets.create("dots", spec.(true))
    {:ok, _} = Widgets.create("plain", put_in(spec.(false), ["title"], "Plain"))

    for id <- ["dots", "plain"] do
      {:ok, _} =
        Widgets.set_data(id, %{},
          series: %{"w" => for(d <- 0..2, do: %{"t" => day(d), "v" => 80 + d})}
        )
    end

    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#widgets-toggle") |> render_click()

    assert found?(view, "#widget-dots-body svg path.widget-chart-dots[data-series=\"1\"]")
    [d] = attr(view, "#widget-dots-body path.widget-chart-dots", "d")
    assert length(String.split(d, "M", trim: true)) == 3
    refute found?(view, "#widget-plain-body path.widget-chart-dots")

    # The hidden table and the summary are as they are without dots.
    assert view |> panel() |> LazyHTML.query("#widget-dots-body table tbody tr") |> Enum.count() ==
             3

    assert attr(view, "#widget-dots-body [role=img]", "aria-label") ==
             attr(view, "#widget-plain-body [role=img]", "aria-label")
  end

  describe "the geometry" do
    @now ~U[2026-12-12 12:00:00Z]

    test "dots go out as plain decimals, and are left out of a long series" do
      series = fn n ->
        points = for i <- 0..(n - 1), do: {DateTime.add(@now, -i * 3600), 1.0e5 + i}
        [%{points: Enum.reverse(points), index: 1, line: "solid", markers: true}]
      end

      %{lines: [%{dots: dots}]} = WidgetChart.build(series.(5), now: @now)
      refute dots =~ "e"
      assert dots =~ ~r/^M\d+\.\d \d+\.\d l0\.01 0/
      assert dots |> String.split("M", trim: true) |> length() == 5

      assert %{lines: [%{dots: nil}]} = WidgetChart.build(series.(61), now: @now)
      assert %{lines: [%{dots: d}]} = WidgetChart.build(series.(60), now: @now)
      assert d
    end

    test "a line spans the window, cut at the left edge at the value it has there" do
      # From 90 on 1 Nov to 80 at the window's start, 5 Dec 12:00, and on.
      points = [{~U[2026-11-01 00:00:00Z], 90}, {~U[2026-12-09 00:00:00Z], 76}, {@now, 70}]

      chart =
        WidgetChart.build([%{points: points, index: 1, line: "solid"}],
          now: @now,
          window: 7 * 86_400
        )

      [%{d: d}] = chart.lines
      # It begins at the left edge, not off it, and ends at the right.
      assert d =~ ~r/^M0\.0 /
      assert d =~ ~r/L1000\.0 1000\.0$/
      # The range covers the value at the edge (about 77.3) down to 70.
      assert Enum.map(chart.y_ticks, &elem(&1, 1)) == [78, 76, 74, 72, 70]
    end

    test "a point after now neither stretches the window nor leaves the plot" do
      # A target trend from 86 on 1 Oct to 78 on 1 Mar, drawn over 90 days.
      target = [{~U[2026-10-01 00:00:00Z], 86}, {~U[2027-03-01 00:00:00Z], 78}]

      chart =
        WidgetChart.build([%{points: target, index: 1, line: "dashed"}],
          now: @now,
          window: 90 * 86_400
        )

      [%{d: d}] = chart.lines
      [{0, from}, {500, _}, {1000, to}] = chart.x_ticks
      assert DateTime.compare(from, DateTime.add(@now, -90 * 86_400)) == :eq
      assert DateTime.compare(to, @now) == :eq

      # Two points: 1 Oct, inside the window, and the right edge, where
      # the line is cut, each inside the plot.
      assert [[x1, y1], [x2, y2]] =
               Regex.scan(~r/[ML](-?[\d.]+) (-?[\d.]+)/, d, capture: :all_but_first)

      assert String.to_float(x1) > 0 and x2 == "1000.0"
      assert Enum.all?([y1, y2], &(String.to_float(&1) >= 0 and String.to_float(&1) <= 1000))

      # The y axis is about the window's values, not 78 on 1 Mar.
      assert Enum.min(Enum.map(chart.y_ticks, &elem(&1, 1))) > 80

      # Without a window, the chart spans the points, future ones included.
      chart = WidgetChart.build([%{points: target, index: 1, line: "dashed"}], now: @now)
      assert [{0, ~U[2026-10-01 00:00:00Z]}, _, {1000, ~U[2027-03-01 00:00:00Z]}] = chart.x_ticks
    end

    test "bars below zero stand on a zero line at the top" do
      points = [{~U[2026-12-10 00:00:00Z], -1000}, {~U[2026-12-11 00:00:00Z], -2000}]

      chart =
        WidgetChart.build([%{points: points, index: 1, line: "solid"}], now: @now, kind: "bar")

      assert hd(chart.y_ticks) == {0.0, 0}
      assert [%{y: y1, height: h1}, %{y: y2, height: h2}] = chart.bars
      assert {y1, y2} == {0.0, 0.0}
      assert h2 == 2 * h1
    end

    test "the axis labels are found in a few steps whatever the figures" do
      for values <- [
            [1.0e20, 1.0e20 + 16_384],
            [1.0e20, 1.0e20],
            [-1.7e308, 1.7e308],
            [10 ** 400, 1],
            [0.1, 0.1 + 1.0e-15]
          ] do
        points =
          values |> Enum.with_index() |> Enum.map(fn {v, i} -> {DateTime.add(@now, -i), v} end)

        task =
          Task.async(fn ->
            WidgetChart.build([%{points: Enum.reverse(points), index: 1, line: "solid"}],
              now: @now
            )
          end)

        assert {:ok, chart} = Task.yield(task, 2000) || Task.shutdown(task)
        assert length(chart.y_ticks) in 2..12
      end
    end

    test "a long series is thinned to what a plot shows, keeping its peaks" do
      points =
        for i <- 0..39_999 do
          {DateTime.add(@now, -40_000 * 60 + i * 60), if(i == 12_345, do: 500, else: rem(i, 7))}
        end

      %{lines: [%{d: d}]} =
        WidgetChart.build([%{points: points, index: 1, line: "solid"}], now: @now)

      drawn = d |> String.split(~r/[ML]/, trim: true) |> length()
      assert drawn <= 400
      # The one peak, 500 among figures of 0 to 6, is still drawn.
      ys =
        ~r/[ML][\d.]+ ([\d.]+)/
        |> Regex.scan(d, capture: :all_but_first)
        |> Enum.map(fn [y] -> String.to_float(y) end)

      assert Enum.min(ys) < 500

      bars =
        WidgetChart.build([%{points: Enum.take(points, -1000), index: 1, line: "solid"}],
          now: @now,
          kind: "bar"
        )

      assert length(bars.bars) == 400
    end

    test "bars start at zero and sit in one slot each" do
      points = [{~U[2026-12-10 00:00:00Z], 1000}, {~U[2026-12-11 00:00:00Z], 2000}]

      chart =
        WidgetChart.build([%{points: points, index: 1, line: "solid"}], now: @now, kind: "bar")

      assert [%{x: x1, height: h1}, %{x: x2, height: h2}] = chart.bars
      assert x2 > x1
      assert h2 == 2 * h1
      assert List.last(chart.y_ticks) == {1000.0, 0}
    end

    test "a sparkline has a target line inside its range" do
      line = WidgetChart.sparkline([{~U[2026-12-11 00:00:00Z], 1}, {@now, 3}], nil, @now, 5)
      assert line.target >= 0 and line.target <= 1000
    end
  end
end
