defmodule JosephWeb.WidgetImageTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Joseph.Widgets.{Spec, Widget}
  alias JosephWeb.WidgetComponents

  @meta %{
    "type" => "image/png",
    "bytes" => 120,
    "width" => 640,
    "height" => 480,
    "sha256" => String.duplicate("ab", 32)
  }

  defp card(body, values \\ %{}, images \\ %{"radar.png" => @meta}) do
    {:ok, spec} =
      Spec.validate(%{
        "title" => "Radar",
        "data" => %{"values" => %{"radar" => "string", "words" => "string"}},
        "body" => body
      })

    widget = %Widget{id: "radar", spec: spec, version: 1, values: values, images: images}

    render_component(&WidgetComponents.card/1, widget: widget, now: DateTime.utc_now())
    |> LazyHTML.from_fragment()
  end

  defp attr(html, selector, name) do
    case html |> LazyHTML.query(selector) |> LazyHTML.attribute(name) do
      [value] -> value
      [] -> nil
    end
  end

  defp present?(html, selector), do: LazyHTML.query(html, selector) |> Enum.count() > 0

  @node %{
    "type" => "image",
    "source" => "radar.png",
    "alt" => "Rain radar map",
    "caption" => "Darker is heavier",
    "aspect" => "4:3",
    "fit" => "cover"
  }

  test "an image is drawn in a figure with its alt, size and caption" do
    html = card(@node)
    img = "#widget-radar-body-img"

    assert attr(html, img, "src") == "/widgets/radar/images/radar.png?v=abababababababab"
    assert attr(html, img, "alt") == "Rain radar map"
    assert attr(html, img, "width") == "640"
    assert attr(html, img, "height") == "480"
    assert attr(html, img, "loading") == "lazy"
    assert attr(html, "#widget-radar-body", "data-fit") == "cover"
    assert attr(html, "#widget-radar-body-frame", "style") == "aspect-ratio: 4 / 3"

    assert html |> LazyHTML.query("figure#widget-radar-body > figcaption") |> LazyHTML.text() =~
             "Darker is heavier"
  end

  test "a bound source switches pictures, and alt may be bound too" do
    node = %{@node | "source" => %{"$value" => "radar"}, "alt" => %{"$value" => "words"}}
    images = %{"a.png" => @meta, "b.webp" => %{@meta | "type" => "image/webp"}}

    html = card(node, %{"radar" => "b.webp", "words" => "Radar at noon"}, images)
    assert attr(html, "#widget-radar-body-img", "src") =~ "/widgets/radar/images/b.webp?v="
    assert attr(html, "#widget-radar-body-img", "alt") == "Radar at noon"
  end

  test "a bound alt or caption is drawn as one line of at most 200 characters" do
    node = %{@node | "alt" => %{"$value" => "words"}, "caption" => %{"$value" => "words"}}
    long = "Rain\nover the hills " <> String.duplicate("a", 300)

    html = card(node, %{"words" => long})
    alt = attr(html, "#widget-radar-body-img", "alt")
    assert String.length(alt) == 200
    assert alt =~ "Rain over the hills"
    refute alt =~ "\n"

    caption = html |> LazyHTML.query("figcaption") |> LazyHTML.text() |> String.trim()
    assert String.length(caption) <= 200

    # Blank, it falls back as an absent one does.
    html = card(%{@node | "alt" => %{"$value" => "words"}}, %{"words" => " \n "})
    assert attr(html, "#widget-radar-body-img", "alt") == "Darker is heavier"
  end

  test "a name with no image shows an empty frame, labelled" do
    for values <- [%{}, %{"radar" => "gone.png"}, %{"radar" => "../x.png"}] do
      html = card(%{@node | "source" => %{"$value" => "radar"}}, values)
      refute present?(html, "img")
      assert attr(html, "#widget-radar-body-missing", "role") == "img"
      assert attr(html, "#widget-radar-body-missing", "aria-label") =~ "Rain radar map"
    end
  end

  test "a decorative image has an empty alt" do
    node = @node |> Map.merge(%{"alt" => "", "decorative" => true}) |> Map.delete("caption")
    html = card(node)
    assert attr(html, "#widget-radar-body-img", "alt") == ""
    refute present?(html, "figcaption")
  end

  test "without aspect or height the frame takes the picture's own shape" do
    html = card(Map.delete(@node, "aspect"))

    assert attr(html, "#widget-radar-body-frame", "style") ==
             "aspect-ratio: 640 / 480; max-width: calc(20rem * 640 / 480)"

    assert attr(html, "#widget-radar-body-frame", "class") =~ "widget-image-natural"

    html = card(@node |> Map.delete("aspect") |> Map.put("height", "m"))
    assert attr(html, "#widget-radar-body-frame", "class") =~ "widget-image-height-m"
  end

  test "text is escaped, never markup" do
    html = card(%{@node | "caption" => "<b>bold</b>", "alt" => ~s(" onerror="x)})
    refute present?(html, "figcaption b")
    assert attr(html, "#widget-radar-body-img", "alt") == ~s(" onerror="x)
    refute attr(html, "#widget-radar-body-img", "onerror")
  end
end
