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
    {:ok, _} = Widgets.create("fitness", fitness.spec)

    weights =
      for {d, v} <- [{20, 84.1}, {7, 83.0}, {3, 82.8}, {0, 82.4}], do: %{"t" => day(d), "v" => v}

    {:ok, _} =
      Widgets.set_data("fitness", fitness.values,
        series: %{
          "weight" => weights,
          "target" => [%{"t" => day(120), "v" => 86}, %{"t" => "2099-03-01", "v" => 78}]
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

    assert attr(view, "#{chart} [role=img]", "aria-label") == [
             "Chart over 90 days. Weight: from 84.1 kg to 82.4 kg; Target: from 86.0 kg to 78.0 kg."
           ]

    assert text(view, "#{chart} .widget-legend") =~ "Target"
    assert text(view, "#{chart} table caption") =~ "the points"
    assert view |> panel() |> LazyHTML.query("#{chart} table tbody tr") |> Enum.count() == 6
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

    test "a line spans the window, keeping the point before it so it runs to the edge" do
      points = [{~U[2026-11-01 00:00:00Z], 90}, {~U[2026-12-05 12:00:00Z], 80}, {@now, 70}]

      chart =
        WidgetChart.build([%{points: points, index: 1, line: "solid"}],
          now: @now,
          window: 7 * 86_400
        )

      [%{d: d}] = chart.lines
      # The first point lies before the left edge, at a negative x.
      assert d =~ ~r/^M-\d/
      assert d =~ ~r/L1000\.0 1000\.0$/
      # The range covers 70 to 80 in round steps.
      assert Enum.map(chart.y_ticks, &elem(&1, 1)) == [80, 77.5, 75, 72.5, 70]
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
