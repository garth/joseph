defmodule Joseph.WidgetChartsSpecTest do
  use ExUnit.Case, async: true

  alias Joseph.Widgets.Spec

  defp spec(body) do
    %{
      "title" => "Meals",
      "data" => %{
        "values" => %{"today" => "number", "target" => "number"},
        "series" => %{"meals" => %{"unit" => "kcal"}, "snacks" => %{"unit" => "kcal"}}
      },
      "body" => body
    }
  end

  defp chart(fields),
    do: spec(Map.merge(%{"type" => "chart", "series" => [%{"series" => "meals"}]}, fields))

  defp progress(fields) do
    spec(
      Map.merge(
        %{"type" => "progress", "value" => %{"$value" => "today"}, "max" => 2000},
        fields
      )
    )
  end

  defp paths({:error, problems}), do: Enum.map(problems, & &1.path)

  describe "progress styles" do
    test "bar, ring and gauge, with marks and segments as on the bar" do
      for style <- ~w(bar ring gauge) do
        assert {:ok, _} =
                 Spec.validate(
                   progress(%{
                     "style" => style,
                     "marks" => [%{"at" => %{"$value" => "target"}, "label" => "Target"}],
                     "segments" => [
                       %{"to" => %{"$value" => "target"}, "tone" => "ok"},
                       %{"tone" => "bad"}
                     ]
                   })
                 )
      end

      assert paths(Spec.validate(progress(%{"style" => "donut"}))) == ["/body/style"]
    end
  end

  describe "chart kinds and stacking" do
    test "area is a kind, and stack goes with areas and bars only" do
      assert {:ok, _} = Spec.validate(chart(%{"kind" => "area"}))
      assert {:ok, _} = Spec.validate(chart(%{"kind" => "area", "stack" => true}))
      assert {:ok, _} = Spec.validate(chart(%{"kind" => "bar", "stack" => true}))
      assert {:ok, _} = Spec.validate(chart(%{"kind" => "line", "stack" => false}))

      assert {:error, [%{path: "/body/kind", message: message}]} =
               Spec.validate(chart(%{"kind" => "line", "stack" => true}))

      assert message =~ "only areas and bars stack"
      assert paths(Spec.validate(chart(%{"stack" => true}))) == ["/body/kind"]
      assert paths(Spec.validate(chart(%{"stack" => "yes"}))) == ["/body/stack"]
      assert paths(Spec.validate(chart(%{"kind" => "pie"}))) == ["/body/kind"]
    end
  end

  describe "buckets" do
    test "take a length that divides a day, or days and weeks, and an op" do
      for every <- ~w(1d 7d 1w 1h 6h 15m), op <- ~w(sum avg min max last count) do
        assert {:ok, _} = Spec.validate(chart(%{"bucket" => %{"every" => every, "op" => op}}))
      end

      assert {:ok, _} =
               Spec.validate(
                 spec(%{
                   "type" => "sparkline",
                   "series" => %{"$series" => "meals"},
                   "bucket" => %{"every" => "1d", "op" => "sum"}
                 })
               )
    end

    test "refuse a length that does not divide a day, an unknown op and stray keys" do
      assert {:error, [%{path: "/body/bucket/every", message: message}]} =
               Spec.validate(chart(%{"bucket" => %{"every" => "7h", "op" => "sum"}}))

      assert message =~ "divide a day"

      assert paths(Spec.validate(chart(%{"bucket" => %{"every" => "1day", "op" => "sum"}}))) ==
               ["/body/bucket/every"]

      assert paths(Spec.validate(chart(%{"bucket" => %{"every" => "1d", "op" => "median"}}))) ==
               ["/body/bucket/op"]

      assert paths(Spec.validate(chart(%{"bucket" => %{"every" => "1d"}}))) ==
               ["/body/bucket/op"]

      assert paths(
               Spec.validate(
                 chart(%{"bucket" => %{"every" => "1d", "op" => "sum", "tz" => "Europe/London"}})
               )
             ) == ["/body/bucket/tz"]

      assert paths(Spec.validate(chart(%{"bucket" => "daily"}))) == ["/body/bucket"]
    end
  end

  describe "the JSON Schema" do
    test "describes style, area, stack and bucket from the same table" do
      defs = Spec.json_schema()["$defs"]

      assert defs["progress"]["properties"]["style"] == %{"enum" => ~w(bar ring gauge)}
      assert defs["progress"]["description"] =~ "ring"
      assert defs["chart"]["properties"]["kind"] == %{"enum" => ~w(line bar area)}
      assert defs["chart"]["properties"]["stack"] == %{"enum" => [true, false]}

      bucket = defs["chart"]["properties"]["bucket"]
      assert bucket["required"] == ["every", "op"]
      assert bucket["properties"]["op"]["enum"] == ~w(sum avg min max last count)
      assert bucket["description"] =~ "daily totals"
      assert defs["sparkline"]["properties"]["bucket"] == bucket

      assert %{
               "if" => %{
                 "required" => ["stack"],
                 "properties" => %{"stack" => %{"const" => true}}
               },
               "then" => %{
                 "required" => ["kind"],
                 "properties" => %{"kind" => %{"enum" => ["area", "bar"]}}
               }
             } in defs["chart"]["allOf"]

      assert Jason.encode!(Spec.json_schema())
    end

    test "the examples pass the checks" do
      {:ok, %{examples: examples}} = Joseph.MCP.WidgetTools.run(nil, "widget_schema", %{})
      meals = Enum.find(examples, &(&1.id == "meals"))
      assert meals.spec["body"]["children"] |> hd() |> Map.get("style") == "ring"
      for example <- examples, do: assert({:ok, _} = Spec.validate(example.spec))
    end
  end
end
