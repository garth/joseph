defmodule JosephWeb.WidgetTabsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias JosephWeb.WidgetComponents

  @bars %{
    "type" => "bars",
    "items" => %{"$value" => "off_pace"},
    "format" => "percent",
    "empty" => "Everything's on pace"
  }

  @node %{
    "type" => "tabs",
    "tabs" => [
      %{"label" => "Today", "body" => @bars},
      %{
        "label" => "Last 7 days",
        "body" => %{
          "type" => "stack",
          "children" => [
            %{@bars | "items" => %{"$value" => "off_pace_week"}},
            %{"type" => "markdown", "text" => "4 to 10 December"}
          ]
        }
      }
    ]
  }

  @values %{
    "off_pace" => [%{"label" => "Protein", "value" => 0.41, "tone" => "info"}],
    "off_pace_week" => [
      %{"label" => "Fibre", "value" => 0.58},
      %{"label" => "Saturated fat", "value" => 1.34, "tone" => "warn"}
    ]
  }

  @id "widget-nutrients-pace-body-0"

  defp draw(node, values \\ @values) do
    data = %{
      widget: "nutrients-pace",
      values: values,
      series: %{},
      declared: %{},
      now: DateTime.utc_now(),
      zone: "Etc/UTC"
    }

    render_component(&WidgetComponents.widget_node/1, node: node, data: data, id: @id)
    |> LazyHTML.from_fragment()
  end

  defp attr(html, selector, name),
    do: html |> LazyHTML.query(selector) |> LazyHTML.attribute(name)

  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  test "a tab list with a tab for each view, the first chosen" do
    html = draw(@node)
    id = @id

    assert attr(html, "##{id}", "phx-hook") == ["WidgetTabs"]
    assert attr(html, "##{id}", "data-default") == ["0"]
    assert attr(html, "##{id}", "data-store") == ["joseph:widget-tab:nutrients-pace:body-0"]
    assert count(html, "##{id}-list[role=tablist] > button[role=tab]") == 2

    assert attr(html, "##{id}-tab-0", "aria-selected") == ["true"]
    assert attr(html, "##{id}-tab-0", "tabindex") == ["0"]
    assert attr(html, "##{id}-tab-0", "aria-controls") == ["#{id}-panel-0"]
    assert attr(html, "##{id}-tab-0", "data-label") == ["Today"]
    assert attr(html, "##{id}-tab-1", "aria-selected") == ["false"]
    assert attr(html, "##{id}-tab-1", "tabindex") == ["-1"]
    assert attr(html, "##{id}-tab-1", "type") == ["button"]

    assert html |> LazyHTML.query("##{id}-tab-1") |> LazyHTML.text() |> String.trim() ==
             "Last 7 days"
  end

  test "every view is drawn, and only the chosen one is shown" do
    html = draw(@node)
    id = @id

    assert attr(html, "##{id}-panel-0", "role") == ["tabpanel"]
    assert attr(html, "##{id}-panel-0", "aria-labelledby") == ["#{id}-tab-0"]
    assert attr(html, "##{id}-panel-0", "hidden") == []
    assert attr(html, "##{id}-panel-1", "hidden") == [""]

    # Each body is drawn at its path, with its own data.
    assert count(html, "##{id}-panel-0 > ##{id}-0 ##{id}-0-list > li") == 1
    assert count(html, "##{id}-panel-1 > ##{id}-1 ##{id}-1-0-list > li") == 2
    assert count(html, "##{id}-panel-1 ##{id}-1-1") == 1
  end

  test "default chooses the tab drawn first" do
    html = draw(Map.put(@node, "default", 1))

    assert attr(html, "##{@id}", "data-default") == ["1"]
    assert attr(html, "##{@id}-tab-1", "aria-selected") == ["true"]
    assert attr(html, "##{@id}-panel-0", "hidden") == [""]
    assert attr(html, "##{@id}-panel-1", "hidden") == []
  end

  test "the tab list is named by its label, or else by the card's title" do
    assert attr(draw(@node), "##{@id}-list", "aria-labelledby") == ["widget-nutrients-pace-title"]
    assert attr(draw(@node), "##{@id}-list", "aria-label") == []

    html = draw(Map.put(@node, "label", "Period"))
    assert attr(html, "##{@id}-list", "aria-label") == ["Period"]
    assert attr(html, "##{@id}-list", "aria-labelledby") == []
  end

  test "a view whose data is missing still draws, with its own empty words" do
    html = draw(@node, %{"off_pace" => []})

    assert count(html, "##{@id}-0-empty") == 1
    assert count(html, "##{@id}-1-0-none") == 1
  end
end
