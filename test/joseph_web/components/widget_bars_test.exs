defmodule JosephWeb.WidgetBarsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias JosephWeb.{WidgetBars, WidgetComponents}

  @node %{
    "type" => "bars",
    "label" => "Off pace",
    "items" => %{"$value" => "off_pace"},
    "format" => "percent",
    "reference" => [%{"value" => 1, "label" => "On pace"}],
    "empty" => "Everything's on pace"
  }

  @two [
    %{"label" => "Protein", "value" => 0.41, "tone" => "info", "note" => "31 of 76 g"},
    %{"label" => "Sodium", "value" => 1.62, "tone" => "warn"}
  ]

  defp draw(node, values) do
    data = %{values: values, series: %{}, declared: %{}, now: DateTime.utc_now(), zone: "Etc/UTC"}

    render_component(&WidgetComponents.widget_node/1, node: node, data: data, id: "w")
    |> LazyHTML.from_fragment()
  end

  defp attr(html, selector, name),
    do: html |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp text(html, selector),
    do:
      html
      |> LazyHTML.query(selector)
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  test "a bar for each item, placed on a scale from 0 to the largest value" do
    html = draw(@node, %{"off_pace" => @two})

    assert count(html, "#w-list > li") == 2
    assert attr(html, "#w-bar-0-fill", "style") == ["left: 0.0%; width: 25.3%"]
    assert attr(html, "#w-bar-0-fill", "data-tone") == ["info"]
    assert attr(html, "#w-bar-1-fill", "style") == ["left: 0.0%; width: 100.0%"]
    assert attr(html, "#w-bar-1-fill", "data-tone") == ["warn"]
    assert attr(html, "#w-bar-1-fill", "data-clipped") == []
    assert attr(html, "#w", "data-orientation") == ["horizontal"]
  end

  test "each item reads as its label, figure, tone and note" do
    html = draw(@node, %{"off_pace" => @two})

    assert text(html, "#w-bar-0") == "Protein : 41%, note , 31 of 76 g"
    assert text(html, "#w-bar-1-figure") == ": 162%, warning"
    assert attr(html, "#w-bar-0 .widget-bars-track", "aria-hidden") == ["true"]
  end

  test "a reference is a tick on every track, named once above them and in words" do
    html = draw(@node, %{"off_pace" => @two})

    assert count(html, ".widget-bars-ref") == 2
    assert attr(html, ".widget-bars-ref", "style") |> Enum.uniq() == ["left: 61.7%"]
    assert text(html, "#w-ref-0") == "On pace 100%"
    assert attr(html, "#w-ref-0", "data-align") == ["centre"]

    assert text(html, "#w-frame > p.sr-only") ==
             "Off pace, 2 bars, on a scale from 0% to 162%; On pace at 100%."
  end

  test "without max the scale stops at twice the largest reference, and a bar past it is cut off" do
    five =
      Enum.zip(~w(Protein Fibre Sodium Sugar Iron), [0.41, 0.55, 1.62, 3.4, 0.2])
      |> Enum.map(fn {label, value} -> %{"label" => label, "value" => value} end)

    html = draw(@node, %{"off_pace" => five})

    assert count(html, "#w-list > li") == 5
    assert attr(html, "#w-bar-3-fill", "style") == ["left: 0.0%; width: 100.0%"]
    assert attr(html, "#w-bar-3-fill", "data-clipped") == [""]
    assert text(html, "#w-bar-3-figure") == ": 340%, past the end of the scale"
    assert attr(html, ".widget-bars-ref", "style") |> Enum.uniq() == ["left: 50.0%"]
    assert text(html, "#w-frame > p.sr-only") =~ "from 0% to 200%"
  end

  test "a max fixes the scale, and a reference past it is said but not drawn" do
    node = @node |> Map.put("max", 0.8)
    html = draw(node, %{"off_pace" => @two})

    assert attr(html, "#w-bar-0-fill", "style") == ["left: 0.0%; width: 51.2%"]
    assert attr(html, "#w-bar-1-fill", "data-clipped") == [""]
    assert count(html, ".widget-bars-ref") == 0
    assert count(html, "#w-ref-0") == 0
    assert text(html, "#w-frame > p.sr-only") =~ "On pace at 100%"
  end

  test "an empty list shows the empty text, and no value yet says so" do
    html = draw(@node, %{"off_pace" => []})
    assert text(html, "#w-empty") == "Everything's on pace"
    assert count(html, "#w-frame") == 0

    assert text(draw(@node, %{}), "#w-none") == "No figures yet"

    bound = Map.put(@node, "empty", %{"$value" => "calm"})
    assert text(draw(bound, %{"off_pace" => [], "calm" => "All\nfine"}), "#w-empty") == "All fine"

    assert text(draw(Map.delete(@node, "empty"), %{"off_pace" => []}), "#w-empty") ==
             "Nothing to show"
  end

  test "stood up, the bars grow from the bottom and the reference is a line across" do
    html = draw(Map.put(@node, "orientation", "vertical"), %{"off_pace" => @two})

    assert attr(html, "#w", "data-orientation") == ["vertical"]
    assert attr(html, "#w-bar-0-fill", "style") == ["bottom: 0.0%; height: 25.3%"]
    assert attr(html, "#w-ref-0", "style") == ["bottom: 61.7%"]
    assert text(html, "#w-ref-0-label") == "On pace 100%"
    assert count(html, ".widget-bars-ref") == 0
    assert attr(html, "#w-list", "style") == ["--bars: 2"]
  end

  test "an item without a tone takes the node's, and a literal list draws too" do
    node =
      @node |> Map.put("items", [%{"label" => "Water", "value" => 0.5}]) |> Map.put("tone", "bad")

    html = draw(node, %{})

    assert attr(html, "#w-bar-0-fill", "data-tone") == ["bad"]
    assert text(html, "#w-bar-0-figure") == ": 50%, problem"
  end

  describe "the geometry" do
    test "negative values hang left of zero" do
      %{bars: [down, up], lo: lo, hi: hi} =
        WidgetBars.build([%{"label" => "a", "value" => -1}, %{"label" => "b", "value" => 3}])

      assert {lo, hi} == {-1, 3}
      assert {down.start, down.size} == {0.0, 25.0}
      assert {up.start, up.size} == {25.0, 75.0}
    end

    test "all zero still has a scale, and huge figures are held in bounds" do
      assert %{lo: 0, hi: 1, bars: [%{size: +0.0}]} =
               WidgetBars.build([%{"label" => "a", "value" => 0}])

      assert %{hi: 1.0e15, refs: [%{value: 1.0e15}]} =
               WidgetBars.build([%{"label" => "a", "value" => 1}],
                 refs: [%{value: 1.0e300, label: nil}]
               )
    end

    test "anything that is not an item is passed over" do
      assert %{bars: [%{label: "ok"}]} =
               WidgetBars.build([
                 %{"label" => "ok", "value" => 1},
                 "x",
                 %{"label" => 3, "value" => 1}
               ])
    end
  end
end
