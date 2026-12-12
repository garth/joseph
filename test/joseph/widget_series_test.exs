defmodule Joseph.WidgetSeriesTest do
  use Joseph.DataCase

  alias Joseph.Widgets
  alias Joseph.Widgets.{Spec, Widget}

  @weight %{
    "title" => "Weight",
    "tz" => "Europe/London",
    "data" => %{
      "values" => %{"state" => "string"},
      "series" => %{
        "weight" => %{"unit" => "kg", "label" => "Weight"},
        "target" => %{"unit" => "kg"}
      }
    },
    "body" => %{
      "type" => "stack",
      "children" => [
        %{
          "type" => "stat",
          "value" => %{"$series" => "weight"},
          "delta" => %{"series" => "weight", "over" => "7d"},
          "good" => "down"
        },
        %{
          "type" => "chart",
          "window" => "90d",
          "series" => [
            %{"series" => "weight"},
            %{"series" => "target", "line" => "dashed"}
          ]
        },
        %{"type" => "sparkline", "series" => %{"$series" => "weight"}, "window" => "7d"}
      ]
    }
  }

  setup do
    root = Path.join(System.tmp_dir!(), "joseph-series-#{System.unique_integer([:positive])}")
    Application.put_env(:joseph, :vault_folders, widgets: Path.join(root, "widgets"))

    on_exit(fn ->
      Application.delete_env(:joseph, :vault_folders)
      Application.delete_env(:joseph, :widgets)
      File.rm_rf!(root)
    end)

    {:ok, _} = Widgets.create("weight", @weight)
    %{dir: Path.join(root, "widgets")}
  end

  describe "the spec" do
    test "a series takes points true or false and nothing else" do
      chart = fn points ->
        put_in(@weight, ["body", "children", Access.at(1), "series"], [
          %{"series" => "weight", "points" => points}
        ])
      end

      assert {:ok, _} = Spec.validate(chart.(true))
      assert {:ok, _} = Spec.validate(chart.(false))

      for bad <- ["dot", 1, nil] do
        assert {:error, problems} = Spec.validate(chart.(bad))
        assert inspect(problems) =~ "/points"
      end

      series = Spec.json_schema() |> inspect(limit: :infinity)
      assert series =~ "\"points\""
    end

    test "series are declared, bound and charted" do
      assert {:ok, spec} = Spec.validate(@weight)
      assert spec["data"]["series"]["weight"] == %{"unit" => "kg", "label" => "Weight"}
    end

    test "a chart or binding to an undeclared series is refused with its path" do
      spec =
        put_in(
          @weight,
          ["body", "children", Access.at(1), "series", Access.at(0), "series"],
          "wieght"
        )

      assert {:error, [%{path: "/body/children/1/series/0/series", message: message}]} =
               Spec.validate(spec)

      assert message =~ "unknown series \"wieght\"; it has: target, weight"

      spec = put_in(@weight, ["body", "children", Access.at(0), "value"], %{"$series" => "nope"})
      assert {:error, [%{path: "/body/children/0/value/$series"}]} = Spec.validate(spec)
    end

    test "a series cannot stand where text is wanted, and a chart takes 1 to 6 series" do
      spec = %{
        "title" => "x",
        "data" => %{"series" => %{"a" => %{}}},
        "body" => %{"type" => "status", "value" => %{"$series" => "a"}}
      }

      assert {:error, [%{path: "/body/value"}]} = Spec.validate(spec)

      spec = put_in(@weight, ["body", "children", Access.at(1), "series"], [])
      assert {:error, [%{path: "/body/children/1/series"}]} = Spec.validate(spec)
    end

    test "points take a date in the widget's zone or an instant, and the last given wins" do
      declared = %{"w" => %{}}

      assert {:ok, %{"w" => points}} =
               Spec.validate_points(
                 %{
                   "w" => [
                     %{"t" => "2026-07-01", "v" => 1},
                     %{"t" => "2026-06-30T23:00:00Z", "v" => 2},
                     %{"t" => "2026-01-01T00:00:00+01:00", "v" => 3}
                   ]
                 },
                 declared,
                 "Europe/London"
               )

      # 1 July in London (summer time) began at 23:00 UTC on 30 June.
      assert points == [{~U[2025-12-31 23:00:00Z], 3}, {~U[2026-06-30 23:00:00Z], 2}]

      assert {:error, [%{path: "/series/w/0/t"}, %{path: "/series/w/1"}]} =
               Spec.validate_points(
                 %{"w" => [%{"t" => "yesterday", "v" => 1}, %{"t" => "2026-01-01", "v" => "1"}]},
                 declared,
                 "Etc/UTC"
               )

      assert {:error, [%{path: "/series/x"}]} =
               Spec.validate_points(%{"x" => []}, declared, "Etc/UTC")
    end
  end

  describe "storage" do
    test "points are kept as CSV, appended, replaced and removed", %{dir: dir} do
      {:ok, _} =
        Widgets.append_data("weight", %{}, %{
          "weight" => [%{"t" => "2026-12-10", "v" => 84.1}, %{"t" => "2026-12-11", "v" => 83.8}]
        })

      assert File.read!(Path.join(dir, "weight/series/weight.csv")) ==
               "t,v\n2026-12-10T00:00:00Z,84.1\n2026-12-11T00:00:00Z,83.8\n"

      {:ok, _} =
        Widgets.append_data("weight", %{}, %{
          "weight" => [%{"t" => "2026-12-11", "v" => 83.6}, %{"t" => "2026-12-12", "v" => 83}]
        })

      {:ok, w} = Widgets.get("weight")

      assert w.series["weight"] == [
               {~U[2026-12-10 00:00:00Z], 84.1},
               {~U[2026-12-11 00:00:00Z], 83.6},
               {~U[2026-12-12 00:00:00Z], 83}
             ]

      {:ok, _} =
        Widgets.set_data("weight", %{},
          series: %{"target" => [%{"t" => "2026-10-01", "v" => 86}]}
        )

      {:ok, w} = Widgets.get("weight")
      assert length(w.series["weight"]) == 3
      assert w.series["target"] == [{~U[2026-09-30 23:00:00Z], 86}]

      {:ok, _} =
        Widgets.remove_data("weight", [], [
          %{"name" => "weight", "from" => "2026-12-11", "to" => "2026-12-11"},
          "target"
        ])

      {:ok, w} = Widgets.get("weight")

      assert w.series["weight"] == [
               {~U[2026-12-10 00:00:00Z], 84.1},
               {~U[2026-12-12 00:00:00Z], 83}
             ]

      assert w.series["target"] == []
      refute File.exists?(Path.join(dir, "weight/series/target.csv"))
    end

    test "a bad line in a series file is skipped and named", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, "weight/series"))

      File.write!(
        Path.join(dir, "weight/series/weight.csv"),
        "t,v\n2026-12-10T00:00:00Z,84.1\nnot a point\n2026-12-11T00:00:00Z,83\n"
      )

      {:ok, w} = Widgets.get("weight")

      assert w.series["weight"] == [
               {~U[2026-12-10 00:00:00Z], 84.1},
               {~U[2026-12-11 00:00:00Z], 83}
             ]

      assert [%{path: "series/weight.csv", message: "line 3 cannot be read: not a point"}] =
               w.problems
    end

    test "a series over its limit is refused whole, naming the sizes" do
      Application.put_env(:joseph, :widgets, max_series_bytes: 100)

      points =
        for d <- 1..10, do: %{"t" => "2026-12-#{String.pad_leading("#{d}", 2, "0")}", "v" => d}

      assert {:error, {:limit, text}} = Widgets.append_data("weight", %{}, %{"weight" => points})
      assert text =~ ~s(series "weight" of weight would be)
      assert text =~ "of 100 bytes"
      {:ok, w} = Widgets.get("weight")
      assert w.series["weight"] == []
    end

    test "a widget and all widgets together have limits too" do
      Application.put_env(:joseph, :widgets, max_widget_bytes: 1500)

      points =
        for d <- 1..28, do: %{"t" => "2026-11-#{String.pad_leading("#{d}", 2, "0")}", "v" => d}

      assert {:error, {:limit, "weight would be " <> _}} =
               Widgets.append_data("weight", %{}, %{"weight" => points})

      Application.put_env(:joseph, :widgets, max_total_bytes: 1500)

      assert {:error, {:limit, "the widgets would take " <> _}} =
               Widgets.append_data("weight", %{}, %{"weight" => points})
    end

    test "a spec that stops declaring a series with points needs drop_data", %{dir: dir} do
      {:ok, _} =
        Widgets.append_data("weight", %{}, %{"target" => [%{"t" => "2026-12-01", "v" => 80}]})

      spec = @weight |> update_in(["data", "series"], &Map.delete(&1, "target"))
      spec = put_in(spec, ["body", "children", Access.at(1), "series"], [%{"series" => "weight"}])

      assert {:error, {:drops_data, ["target"]}} = Widgets.update("weight", spec)
      assert {:ok, %Widget{series: series}} = Widgets.update("weight", spec, drop_data: true)
      refute Map.has_key?(series, "target")
      refute File.exists?(Path.join(dir, "weight/series/target.csv"))
    end
  end
end
