defmodule JosephWeb.WidgetProgressTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias JosephWeb.WidgetComponents

  @calories %{
    "type" => "progress",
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

  defp draw(node, values) do
    data = %{values: values, series: %{}, declared: %{}, now: DateTime.utc_now(), zone: "Etc/UTC"}

    render_component(&WidgetComponents.widget_node/1, node: node, data: data, id: "w")
    |> LazyHTML.from_fragment()
  end

  defp eaten(n), do: draw(@calories, %{"eaten" => n, "target" => 1830, "standard" => 2424})

  defp sections(html) do
    for el <- LazyHTML.query(html, "#w-bar > i") do
      {LazyHTML.attribute(el, "data-tone") |> hd(), LazyHTML.attribute(el, "style") |> hd(),
       LazyHTML.attribute(el, "data-end") != []}
    end
  end

  defp attr(html, selector, name),
    do: html |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp text(html, selector),
    do: html |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  test "show amount: the figure is the value alone, the meter still says the max" do
    node = Map.put(@calories, "show", "amount")
    html = draw(node, %{"eaten" => 1785, "target" => 1830, "standard" => 2424})
    plain = eaten(1785)

    assert text(html, "#w-figure") == "1,785 kcal"
    assert text(plain, "#w-figure") == "1,785 of 2,424 kcal"
    assert [valuetext] = attr(html, "#w-bar", "aria-valuetext")
    assert valuetext =~ "1,785 of 2,424 kcal"
    assert attr(html, "#w-bar", "aria-valuemax") == ["2424"]
    assert sections(html) == sections(plain)
    assert count(html, ".widget-tick") == 2
  end

  test "under target: one green section, the marks with labels, and how far under" do
    html = eaten(1785)

    assert [{"ok", "left: 0.0%; width: 73.6%", true}] = sections(html)
    assert count(html, ".widget-tick") == 2
    assert text(html, "#w-mark-0") =~ "Target"
    assert text(html, "#w-mark-0") =~ "1,830 kcal"
    assert text(html, "#w-mark-1") =~ "Standard"
    assert attr(html, "#w-mark-1", "data-align") == ["end"]
    assert text(html, "#w-position") == "45 kcal under Target"

    assert attr(html, "#w-bar", "aria-valuetext") == [
             "1,785 of 2,424 kcal; Target 1,830 kcal, Standard 2,424 kcal; 45 kcal under Target"
           ]
  end

  test "between target and standard: green to the target, then orange" do
    html = eaten(2100)

    assert [
             {"ok", "left: 0.0%; width: 75.5%", false},
             {"warn", "left: 75.5%; width: 11.1%", true}
           ] =
             sections(html)

    assert text(html, "#w-position") == "270 kcal over Target, 324 kcal under Standard"
    refute attr(html, "#w-bar", "data-clipped") |> Enum.any?()
  end

  test "over standard: the bar stretches to the value with standard marked, and the rest is red" do
    html = eaten(2700)

    # 2,700 is the end of the bar now, and 2,424 sits at 89.8%.
    assert [
             {"ok", "left: 0.0%; width: 67.8%", false},
             {"warn", "left: 67.8%; width: 22.0%", false},
             {"bad", "left: 89.8%; width: 10.2%", true}
           ] = sections(html)

    assert attr(html, "#w-mark-1", "style") == ["left: 89.8%"]
    assert text(html, "#w-position") == "276 kcal over Standard"
    assert attr(html, "#w-bar", "aria-valuenow") == ["2424"]
    assert hd(attr(html, "#w-bar", "aria-valuetext")) =~ "2,700 of 2,424 kcal"
  end

  test "far over: the bar stops at twice max, filled to the end and marked clipped" do
    html = eaten(6000)

    assert attr(html, "#w-bar", "data-clipped") == [""]
    assert {"bad", "left: 50.0%; width: 50.0%", true} = List.last(sections(html))
    assert attr(html, "#w-mark-1", "style") == ["left: 50.0%"]
    assert text(html, "#w-position") == "3,576 kcal over Standard"
  end

  test "marks close together put the second label above the bar" do
    node =
      Map.put(@calories, "marks", [
        %{"at" => 2300, "label" => "A"},
        %{"at" => 2400, "label" => "B"}
      ])

    html = draw(node, %{"eaten" => 100, "target" => 1830, "standard" => 2424})

    assert count(html, ".widget-marks-above #w-mark-1") == 1
    assert count(html, ".widget-marks:not(.widget-marks-above) #w-mark-0") == 1
  end

  test "a boundary not yet known leaves its section out, and the next tone carries on" do
    html = draw(@calories, %{"eaten" => 2000, "standard" => 2424})

    assert [{"warn", "left: 0.0%; width: 82.5%", true}] = sections(html)
    assert count(html, "#w-mark-0") == 0
    assert text(html, "#w-position") == "424 kcal under Standard"
  end

  test "with no figure the bar is empty and says so" do
    html = draw(@calories, %{"target" => 1830, "standard" => 2424})

    assert sections(html) == []
    assert text(html, "#w-figure") == "No figure yet"
    assert count(html, "#w-position") == 0
  end

  describe "a bar with thresholds" do
    @old %{
      "type" => "progress",
      "value" => %{"$value" => "eaten"},
      "max" => 2000,
      "unit" => "kcal",
      "thresholds" => [%{"at" => 0.5, "tone" => "ok"}, %{"at" => 0.9, "tone" => "warn"}],
      "over" => "bad"
    }

    test "takes one tone for the whole bar, as before" do
      html = draw(@old, %{"eaten" => 1500})

      assert attr(html, "#w-bar", "data-tone") == ["ok"]
      assert [{"ok", "left: 0.0%; width: 75.0%", true}] = sections(html)
      assert count(html, ".widget-tick") == 0
      assert count(html, "#w-position") == 0
      assert attr(html, "#w-bar", "aria-valuetext") == ["1,500 of 2,000 kcal"]

      assert attr(draw(@old, %{"eaten" => 1900}), "#w-bar", "data-tone") == ["warn"]
      assert attr(draw(@old, %{"eaten" => 500}), "#w-bar", "data-tone") == []
    end

    test "past max takes over and shows a tick at max" do
      html = draw(@old, %{"eaten" => 2500})

      assert attr(html, "#w-bar", "data-tone") == ["bad"]
      assert [{"bad", "left: 0.0%; width: 100.0%", true}] = sections(html)
      assert attr(html, "#w-mark-max", "style") == ["left: 80.0%"]
      assert text(html, "#w-mark-max") == "2,000 kcal"
      assert attr(html, "#w-bar", "aria-valuetext") == ["2,500 of 2,000 kcal; Max 2,000 kcal"]
    end
  end
end
