defmodule Joseph.WidgetTabsTest do
  use ExUnit.Case, async: true

  alias Joseph.MCP.WidgetTools
  alias Joseph.Widgets.Spec

  @today %{
    "type" => "bars",
    "items" => %{"$value" => "off_pace"},
    "format" => "percent",
    "reference" => [%{"value" => 1, "label" => "On pace"}],
    "empty" => "Everything's on pace"
  }

  @week %{@today | "items" => %{"$value" => "off_pace_week"}}

  defp spec(tabs_node) do
    %{
      "title" => "Nutrients off pace",
      "data" => %{"values" => %{"off_pace" => "items", "off_pace_week" => "items"}},
      "body" => tabs_node
    }
  end

  defp tabs(tabs, extra \\ %{}), do: Map.merge(%{"type" => "tabs", "tabs" => tabs}, extra)

  defp two,
    do: [%{"label" => "Today", "body" => @today}, %{"label" => "Last 7 days", "body" => @week}]

  defp problems(spec, limits \\ []) do
    {:error, problems} = Spec.validate(spec, limits)
    Enum.map(problems, &{&1.path, &1.message})
  end

  defp paths(spec, limits \\ []), do: spec |> problems(limits) |> Enum.map(&elem(&1, 0))

  test "two tabs, each with its own body, pass as they are" do
    node = tabs(two(), %{"default" => 1, "label" => "Period"})
    assert {:ok, %{"body" => ^node}} = Spec.validate(spec(node))
  end

  test "from two to four tabs" do
    tab = fn i -> %{"label" => "Tab #{i}", "body" => @today} end

    assert {:ok, _} = Spec.validate(spec(tabs(Enum.map(1..4, tab))))
    assert paths(spec(tabs([tab.(1)]))) == ["/body/tabs"]
    assert paths(spec(tabs(Enum.map(1..5, tab)))) == ["/body/tabs"]
    assert paths(spec(tabs([]))) == ["/body/tabs"]
    assert paths(spec(tabs(%{"label" => "Today"}))) == ["/body/tabs"]
    assert paths(spec(%{"type" => "tabs"})) == ["/body/tabs"]
  end

  test "a label is a short line, not blank, and different from the others" do
    long = String.duplicate("a", 21)

    assert paths(spec(tabs([%{"label" => long, "body" => @today}, Enum.at(two(), 1)]))) ==
             ["/body/tabs/0/label"]

    assert {:ok, _} =
             Spec.validate(
               spec(
                 tabs([
                   %{"label" => String.duplicate("a", 20), "body" => @today},
                   Enum.at(two(), 1)
                 ])
               )
             )

    assert paths(spec(tabs([%{"label" => "  ", "body" => @today}, Enum.at(two(), 1)]))) ==
             ["/body/tabs/0/label"]

    assert paths(spec(tabs([%{"label" => "To\nday", "body" => @today}, Enum.at(two(), 1)]))) ==
             ["/body/tabs/0/label"]

    assert paths(spec(tabs([%{"label" => 7, "body" => @today}, Enum.at(two(), 1)]))) ==
             ["/body/tabs/0/label"]

    assert problems(
             spec(
               tabs([
                 %{"label" => "Today", "body" => @today},
                 %{"label" => "today ", "body" => @week}
               ])
             )
           ) ==
             [{"/body/tabs/1/label", "each tab needs a label of its own"}]
  end

  test "a tab has a label and a body and nothing else" do
    assert paths(
             spec(
               tabs([
                 %{"body" => @today},
                 %{"label" => "Week"},
                 %{"label" => "Month", "body" => @week, "icon" => "hero-sun"},
                 "Year"
               ])
             )
           ) == ["/body/tabs/0/label", "/body/tabs/1/body", "/body/tabs/2/icon", "/body/tabs/3"]
  end

  test "each body is checked as a node, bindings and all" do
    bad = %{@today | "items" => %{"$value" => "missing"}}

    assert paths(spec(tabs([%{"label" => "Today", "body" => bad}, Enum.at(two(), 1)]))) ==
             ["/body/tabs/0/body/items/$value"]

    assert paths(
             spec(tabs([%{"label" => "Today", "body" => %{"type" => "nope"}}, Enum.at(two(), 1)]))
           ) ==
             ["/body/tabs/0/body/type"]
  end

  describe "a value bound to a line inside a tab" do
    # An image's alt and caption and a bars node's empty, each in the body
    # of the second tab, are held to their line as they are anywhere else.
    @image %{
      "type" => "image",
      "source" => "radar.png",
      "alt" => %{"$value" => "alt"},
      "caption" => %{"$value" => "caption"}
    }

    defp bound_spec do
      %{
        "title" => "Rain",
        "data" => %{
          "values" => %{
            "alt" => "string",
            "caption" => "string",
            "empty" => "string",
            "off_pace" => "items"
          }
        },
        "body" =>
          tabs([
            %{"label" => "List", "body" => %{@today | "empty" => %{"$value" => "empty"}}},
            %{"label" => "Radar", "body" => %{"type" => "stack", "children" => [@image]}}
          ])
      }
    end

    test "is found, for alt, caption and empty" do
      assert {:ok, spec} = Spec.validate(bound_spec())

      assert Spec.line_bindings(spec) == %{
               "alt" => {200, "alt"},
               "caption" => {200, "caption"},
               "empty" => {120, "empty"}
             }
    end

    test "is refused when it is not a line, or too long, or a blank alt" do
      {:ok, spec} = Spec.validate(bound_spec())

      assert [%{path: "/values/alt"}] = Spec.check_bound_lines(%{"alt" => "​​"}, spec)
      assert [%{path: "/values/alt"}] = Spec.check_bound_lines(%{"alt" => "one\ntwo"}, spec)

      assert [%{path: "/values/caption"}] =
               Spec.check_bound_lines(%{"caption" => String.duplicate("a", 201)}, spec)

      assert [%{path: "/values/empty"}] =
               Spec.check_bound_lines(%{"empty" => "Everything's\non pace"}, spec)

      assert [%{path: "/values/empty"}] =
               Spec.check_bound_lines(%{"empty" => String.duplicate("a", 121)}, spec)

      assert Spec.check_bound_lines(
               %{"alt" => "Rain radar", "caption" => "Now", "empty" => "All on pace"},
               spec
             ) == []
    end
  end

  test "default names one of the tabs" do
    assert {:ok, _} = Spec.validate(spec(tabs(two(), %{"default" => 0})))

    assert problems(spec(tabs(two(), %{"default" => 2}))) ==
             [{"/body/default", "there are 2 tabs, so default is from 0 to 1"}]

    assert paths(spec(tabs(two(), %{"default" => 4}))) == ["/body/default"]
    assert paths(spec(tabs(two(), %{"default" => -1}))) == ["/body/default"]
    assert paths(spec(tabs(two(), %{"default" => "1"}))) == ["/body/default"]
  end

  test "the bodies count towards the limits on nodes and depth" do
    # tabs (1) + a stack (1) holding 3 bars + bars (1) = 6 nodes, 3 deep.
    stack = %{"type" => "stack", "children" => [@today, @today, @today]}
    node = tabs([%{"label" => "Today", "body" => stack}, Enum.at(two(), 1)])

    assert Spec.count_nodes(node) == 6
    assert {:ok, _} = Spec.validate(spec(node), max_nodes: 6, max_depth: 3)

    assert problems(spec(node), max_nodes: 5) ==
             [{"/body", "the body has 6 nodes; at most 5 are allowed"}]

    assert problems(spec(node), max_depth: 2) ==
             [{"/body", "the body is nested more than 2 levels deep"}]
  end

  test "the JSON Schema has the node, from the same table" do
    schema = Spec.json_schema()
    tabs = schema["$defs"]["tabs"]

    assert %{"$ref" => "#/$defs/tabs"} in schema["$defs"]["node"]["oneOf"]
    assert tabs["required"] == ["type", "tabs"]
    assert tabs["properties"]["tabs"]["minItems"] == 2
    assert tabs["properties"]["tabs"]["maxItems"] == 4
    assert tabs["properties"]["tabs"]["items"]["properties"]["label"]["maxLength"] == 20

    assert tabs["properties"]["tabs"]["items"]["properties"]["body"] == %{
             "$ref" => "#/$defs/node"
           }

    assert tabs["properties"]["default"] == %{"type" => "integer", "minimum" => 0, "maximum" => 3}
    assert "tabs" in Spec.node_types()
  end

  test "every example in widget_schema passes, its values too" do
    {:ok, %{examples: examples}} = WidgetTools.run(nil, "widget_schema", %{})

    for example <- examples do
      assert {:ok, spec} = Spec.validate(example.spec), example.id
      assert {:ok, _} = Spec.validate_values(example.values, spec["data"]["values"]), example.id
    end

    pace = Enum.find(examples, &(&1.id == "nutrients-pace"))
    [tabs, _as_of] = pace.spec["body"]["children"]

    assert Enum.map(tabs["tabs"], & &1["label"]) == ["Today", "Last 7 days"]
  end
end
