defmodule Joseph.Workspaces.IconImageTest do
  use ExUnit.Case, async: true

  import Joseph.ImageFixtures

  alias Joseph.Workspaces.IconImage

  @svg ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><circle cx="16" cy="16" r="12" fill="#c0392b"/></svg>)

  # An ICO whose pictures are `entries`, each `{width, height, bytes}`.
  defp ico(entries) do
    count = length(entries)
    start = 6 + 16 * count

    {dir, data, _} =
      Enum.reduce(entries, {<<>>, <<>>, start}, fn {w, h, bytes}, {dir, data, offset} ->
        entry =
          <<rem(w, 256), rem(h, 256), 0, 0, 1::little-16, 32::little-16,
            byte_size(bytes)::little-32, offset::little-32>>

        {dir <> entry, data <> bytes, offset + byte_size(bytes)}
      end)

    <<0, 0, 1, 0, count::little-16>> <> dir <> data
  end

  # The header of a 32-bit BMP picture in an ICO, with its pixels.
  defp bmp(w, h),
    do:
      <<40::little-32, w::little-32, h * 2::little-32, 1::little-16, 32::little-16>> <>
        :binary.copy(<<0>>, 24 + w * h * 4)

  describe "raster pictures" do
    test "a PNG is kept as it is, with its size" do
      png = png(32, 32)
      assert {:ok, %{type: "image/png", data: ^png, width: 32, height: 32}} = IconImage.check(png)
    end

    test "JPEG, WebP and GIF pass" do
      for {bytes, type} <- [
            {jpeg(16, 16), "image/jpeg"},
            {webp(16, 16), "image/webp"},
            {gif(16, 16), "image/gif"}
          ] do
        assert {:ok, %{type: ^type}} = IconImage.check(bytes)
      end
    end

    test "a picture over the size limits is refused" do
      assert {:error, text} = IconImage.check(gif(4000, 10))
      assert text =~ "at most 2048"

      big = png(10, 10) <> :binary.copy(<<0>>, IconImage.max_bytes())
      assert {:error, text} = IconImage.check(big)
      assert text =~ "over the limit"
    end

    test "what is no picture is refused" do
      assert {:error, _} = IconImage.check("")
      assert {:error, _} = IconImage.check("hello")
      assert {:error, _} = IconImage.check(<<0x89, "PNG\r\n", 0x1A, "\n", "cut">>)
      assert {:error, _} = IconImage.check("<html><body>no</body></html>")
    end
  end

  describe "ICO" do
    test "the largest PNG inside is kept in place of the ICO" do
      small = png(16, 16)
      large = png(48, 48)

      assert {:ok, %{type: "image/png", data: ^large, width: 48, height: 48}} =
               IconImage.check(ico([{16, 16, small}, {48, 48, large}]))
    end

    test "an ICO of BMP pictures is kept whole" do
      file = ico([{16, 16, bmp(16, 16)}, {32, 32, bmp(32, 32)}])

      assert {:ok, %{type: "image/x-icon", data: ^file, width: 32, height: 32}} =
               IconImage.check(file)
    end

    test "a damaged ICO is refused" do
      assert {:error, _} = IconImage.check(<<0, 0, 1, 0, 0, 0>>)
      assert {:error, _} = IconImage.check(<<0, 0, 1, 0, 1, 0>> <> :binary.copy(<<0>>, 4))

      # A picture said to lie past the end of the file.
      <<head::binary-size(18), _offset::binary-size(4), rest::binary>> =
        ico([{16, 16, png(16, 16)}])

      assert {:error, _} = IconImage.check(head <> <<100_000::little-32>> <> rest)

      # A picture that is neither PNG nor BMP.
      assert {:error, _} = IconImage.check(ico([{16, 16, "not a picture at all, no"}]))
    end

    test "a BMP picture cut short of the pixels its header promises is refused" do
      # A 40-byte header that says 16 by 16 at 32 bits, with no pixels.
      header = binary_part(bmp(16, 16), 0, 40)
      assert {:error, text} = IconImage.check(ico([{16, 16, header}]))
      assert text =~ "damaged or cut short"

      # Only the header's first 12 bytes.
      assert {:error, _} = IconImage.check(ico([{16, 16, binary_part(header, 0, 12)}]))

      # One byte short of the pixels.
      whole = bmp(16, 16)

      assert {:error, _} =
               IconImage.check(ico([{16, 16, binary_part(whole, 0, byte_size(whole) - 1)}]))

      # An 8-bit picture needs its palette too.
      eight =
        <<40::little-32, 16::little-32, 32::little-32, 1::little-16, 8::little-16>> <>
          :binary.copy(<<0>>, 24)

      assert {:error, _} = IconImage.check(ico([{16, 16, eight <> :binary.copy(<<0>>, 256)}]))

      assert {:ok, %{type: "image/x-icon"}} =
               IconImage.check(ico([{16, 16, eight <> :binary.copy(<<0>>, 1024 + 256)}]))
    end
  end

  describe "SVG that costs too much, or that the check once failed on" do
    @ns ~s(xmlns="http://www.w3.org/2000/svg")

    test "a character that the first 512 bytes end part way through is no fault" do
      for pad <- 456..466 do
        svg = ~s(<svg #{@ns}><title>) <> String.duplicate("a", pad) <> "éééé</title></svg>"
        assert {:ok, %{type: "image/svg+xml"}} = IconImage.check(svg)
      end

      latin = ~s(<?xml version="1.0" encoding="ISO-8859-1"?><svg #{@ns}/>)
      assert {:error, text} = IconImage.check(latin)
      assert text =~ "an encoding other than UTF-8"

      assert {:error, text} = IconImage.check("\uFEFF" <> latin)
      assert text =~ "an encoding other than UTF-8"
    end

    # Twelve parts, each drawing the one before it twice by `refer`, and
    # `top`, which draws the last.
    defp nested(part, refer, top) do
      defs =
        for i <- 1..12, into: "" do
          part.("a#{i}", String.duplicate(refer.("a#{i - 1}"), 2))
        end

      ~s|<svg #{@ns} xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 16 16">| <>
        top.("a12") <> ~s|<defs><rect id="a0" width="1" height="1"/>#{defs}</defs></svg>|
    end

    defp group(id, inner), do: ~s|<g id="#{id}">#{inner}</g>|
    defp used(id), do: ~s|<use href="##{id}"/>|

    test "references that draw a little are no fault" do
      plain =
        ~s|<svg #{@ns}><use href="#r"/><use href="#r"/><rect id="r" width="1" height="1"/></svg>|

      grid =
        ~s|<svg #{@ns} viewBox="0 0 9 9"><defs><rect id="dot" width="2" height="2"/>| <>
          ~s|<g id="row"><use href="#dot"/><use href="#dot" x="3"/><use href="#dot" x="6"/></g>| <>
          ~s|</defs><use href="#row"/><use href="#row" y="3"/><use href="#row" y="6"/></svg>|

      masked =
        ~s|<svg #{@ns}><defs><clipPath id="c"><rect width="4" height="4"/></clipPath>| <>
          ~s|<mask id="m"><rect width="8" height="8" fill="#fff" clip-path="url(#c)"/></mask>| <>
          ~s|</defs><style>.a{mask:url(#m)}</style><rect class="a" width="8" height="8"/></svg>|

      # A browser draws nothing for a reference that leads back to itself.
      itself = ~s|<svg #{@ns}><g id="s"><use href="#s"/></g></svg>|

      for svg <- [plain, grid, masked, itself] do
        assert {:ok, %{type: "image/svg+xml"}} = IconImage.check(svg)
      end
    end

    # Second review of PR #272, finding 1: a reference to a gradient was
    # followed like one to a shape, so an icon as a drawing program writes
    # it, one class and one gradient for each shape and the stops shared,
    # was refused.
    test "shapes with a gradient each, the gradients sharing their stops, are no fault" do
      icon = fn count, font ->
        gradients =
          for i <- 1..count, into: "" do
            ~s|<linearGradient id="g#{i}" xlink:href="#stops" x1="#{i}" x2="#{i + 1}"/>|
          end

        rules = for i <- 1..count, into: "", do: ".s#{i}{fill:url(#g#{i})}"
        shapes = for i <- 1..count, into: "", do: ~s|<rect class="s#{i}" x="#{i}" width="1"/>|

        ~s|<svg #{@ns} xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 64 64">| <>
          ~s|<defs><linearGradient id="stops"><stop offset="0" stop-color="#fff"/>| <>
          ~s|<stop offset="1" stop-color="#000"/></linearGradient>#{gradients}</defs>| <>
          ~s|<style>#{font}#{rules}</style>#{shapes}</svg>|
      end

      for {count, font} <- [{20, "text{font-family:'Arial'}"}, {40, ""}, {160, ""}] do
        assert {:ok, %{type: "image/svg+xml"}} = IconImage.check(icon.(count, font))
      end
    end

    # Second review of PR #272, finding 2: the check trimmed an id, which
    # a browser does not, and kept a line break in a link, which a browser
    # drops. Either hid every level of the references from the count.
    test "an id is taken as written, and a link without its tabs and line breaks" do
      decoy = fn id -> ~s|<g id=" #{id}"/>| <> used(id) end
      assert {:error, text} = IconImage.check(nested(&group/2, &used/1, decoy))
      assert text =~ "references that draw too much"

      # An id that only looks like the one a link names is another name.
      spaced = &~s|<g id=" #{&1}">#{&2}</g>|
      assert {:ok, _} = IconImage.check(nested(spaced, &used/1, &used/1))

      for gap <- ["&#10;", "&#13;", "&#9;"] do
        broken = &~s|<use href="#a#{gap}#{String.trim_leading(&1, "a")}"/>|
        assert {:error, text} = IconImage.check(nested(&group/2, broken, broken))
        assert text =~ "references that draw too much"
      end
    end

    test "a use that draws uses, level upon level, is refused" do
      for refer <- [&used/1, &~s|<use xlink:href="##{&1}"/>|] do
        assert {:error, text} = IconImage.check(nested(&group/2, refer, &used/1))
        assert text =~ "references that draw too much"
      end
    end

    for {name, tag, attribute, extra} <- [
          {"mask", "mask", "mask", ""},
          {"clip path", "clipPath", "clip-path", ""},
          {"marker", "marker", "marker-end", ""},
          {"pattern", "pattern", "fill", ~s| width="2" height="2"|}
        ] do
      test "a #{name} inside a #{name}, level upon level, is refused like a use" do
        {tag, attribute, extra} = {unquote(tag), unquote(attribute), unquote(extra)}
        part = &~s|<#{tag} id="#{&1}"#{extra}>#{&2}</#{tag}>|
        refer = &~s|<path d="M0 0h9v9z" #{attribute}="url(##{&1})"/>|
        top = &~s|<path d="M0 0h9v9z" style="#{attribute}: url(  '##{&1}' )"/>|

        assert {:error, text} = IconImage.check(nested(part, refer, top))
        assert text =~ "references that draw too much"
      end
    end

    test "a link is followed as a browser reads it" do
      for refer <- [
            &~s|<use href="#%61#{String.trim_leading(&1, "a")}"/>|,
            &~s|<use href=" ##{&1} "/>|,
            &~s|<use href="##{&1}" xlink:href="#none"/>|
          ] do
        assert {:error, text} = IconImage.check(nested(&group/2, refer, refer))
        assert text =~ "references that draw too much"
      end
    end

    test "a reference in a style sheet counts for each element it could style" do
      part = &~s|<g id="#{&1}"><rect class="m#{&1}"/><rect class="m#{&1}"/>#{&2}</g>|
      rules = for i <- 1..12, into: "", do: ".ma#{i}{mask:url(#a#{i - 1})}"

      sheet = fn css ->
        nested(part, fn _ -> "" end, fn id ->
          ~s|<style>#{css}</style><rect width="9" height="9" mask="url(##{id})"/>|
        end)
      end

      assert {:error, text} = IconImage.check(sheet.(rules))
      assert text =~ "references that draw too much"

      assert {:ok, _} = IconImage.check(sheet.(".other{mask:url(#a1)}"))
    end

    test "a side too long to be a size counts as not given" do
      for size <- [
            ~s(viewBox="0 0 1e100 1e100"),
            ~s(viewBox="0 0 99999999999999999999 99999999999999999999"),
            ~s(width="1e30" height="99999999999999999999px")
          ] do
        assert {:ok, %{width: nil, height: nil}} = IconImage.check(~s(<svg #{@ns} #{size}/>))
      end

      assert {:ok, %{width: 7, height: 9}} =
               IconImage.check(~s(<svg #{@ns} viewBox="0 0 1e100 1e100" width="7" height="9"/>))

      assert {:ok, %{width: 1_000_000, height: 2}} =
               IconImage.check(~s(<svg #{@ns} viewBox="0 0 1000000 2"/>))
    end

    test "a url() that is never closed is refused without a long wait" do
      unit = "url(" <> String.duplicate(" ", 4400) <> "'x url(#a) "
      svg = ~s(<svg #{@ns}><style>) <> String.duplicate(unit, 110) <> "</style></svg>"

      {micros, result} = :timer.tc(fn -> IconImage.check(svg) end)
      assert {:error, text} = result
      assert text =~ "a url() that cannot be read"
      assert micros < 2_000_000
    end
  end

  describe "SVG" do
    test "a plain SVG passes, with the size of its viewBox" do
      assert {:ok, %{type: "image/svg+xml", data: @svg, width: 32, height: 32}} =
               IconImage.check(@svg)
    end

    test "an XML declaration, comments, internal links and gradients pass" do
      svg = """
      <?xml version="1.0" encoding="UTF-8"?>
      <!-- An icon -->
      <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="64" height="48">
        <defs><linearGradient id="g"><stop offset="0" stop-color="red"/></linearGradient>
        <path id="p" d="M0 0h10v10z"/></defs>
        <style>.a { fill: url(#g); }</style>
        <rect class="a" width="64" height="48" fill="url(#g)"/>
        <use xlink:href="#p"/><use href="#p"/>
        <image href="data:image/png;base64,#{Base.encode64(png(4, 4))}"/>
      </svg>
      """

      assert {:ok, %{type: "image/svg+xml", width: 64, height: 48}} = IconImage.check(svg)
    end

    test "an SVG that could run or fetch anything is refused" do
      for body <- [
            ~s|<script>alert(1)</script>|,
            ~s|<SCRIPT>alert(1)</SCRIPT>|,
            ~s|<circle r="4" onload="alert(1)"/>|,
            ~s|<circle r="4" ONCLICK = 'alert(1)'/>|,
            ~s|<a href="https://example.com"><circle r="4"/></a>|,
            ~s|<a xlink:href="javascript:alert(1)"><circle r="4"/></a>|,
            ~s|<foreignObject><div>hi</div></foreignObject>|,
            ~s|<iframe src="https://example.com"/>|,
            ~s|<embed src="x.swf"/>|,
            ~s|<object data="x"/>|,
            ~s|<image href="https://example.com/track.png"/>|,
            ~s|<image href="other.svg"/>|,
            ~s|<image href="data:image/svg+xml;base64,PHN2Zz4="/>|,
            ~s|<image href="data:text/html,hi"/>|,
            ~s|<use href="sprites.svg#icon"/>|,
            ~s|<set attributeName="href" to="javascript:alert(1)"/>|,
            ~s|<animate attributeName="href" values="javascript:alert(1)"/>|,
            ~s|<style>@import url(https://example.com/x.css);</style>|,
            ~s|<rect fill="url(https://example.com/x)"/>|,
            ~s|<rect style="fill: url('other.svg#g')"/>|,
            ~s|<rect fill="vbscript:x"/>|
          ] do
        svg = ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8">#{body}</svg>)
        assert {:error, _} = IconImage.check(svg), body
      end
    end

    test "an SVG with a DOCTYPE, an entity or a style sheet instruction is refused" do
      for head <- [
            ~s|<!DOCTYPE svg [<!ENTITY x "y">]>|,
            ~s|<!ENTITY x SYSTEM "file:///etc/passwd">|,
            ~s|<?xml-stylesheet href="x.css"?>|
          ] do
        svg = head <> @svg
        assert {:error, _} = IconImage.check(svg), head
      end
    end

    test "what a deny-list of patterns missed is refused" do
      xhtml = ~s(xmlns:x="http://www.w3.org/1999/xhtml")
      xlink = ~s(xmlns:x="http://www.w3.org/1999/xlink")
      svgns = ~s(xmlns:s="http://www.w3.org/2000/svg")

      for {attrs, body} <- [
            # Namespace prefixes.
            {svgns, ~s|<s:script>alert(1)</s:script>|},
            {svgns, ~s|<s:foreignObject/>|},
            {svgns, ~s|<s:a href="#x"><s:rect/></s:a>|},
            {svgns, ~s|<s:set attributeName="href" to="#x"/>|},
            {xhtml, ~s|<x:iframe src="https://example.com"/>|},
            {xhtml, ~s|<x:script>alert(1)</x:script>|},
            {xlink, ~s|<use x:href="https://example.com/x.svg#a"/>|},
            # Character references, which the parser decodes first.
            {"", ~s|<animate attributeName="&#104;ref" values="https://example.com"/>|},
            {"", ~s|<rect fill="&#x75;rl(https://example.com/x)"/>|},
            {"", ~s|<style>@&#x69;mport "https://example.com/x.css";</style>|},
            {"", ~s|<rect &#x6f;nclick="x()"/>|},
            # CSS escapes.
            {"", ~s|<style>@\\69mport "https://example.com/x.css";</style>|},
            {"", ~s|<rect style="fill: u\\72l(https://example.com/x)"/>|},
            {"", ~s|<rect fill="u\\72l(https://example.com/x)"/>|},
            # Functions that fetch, and other at-rules.
            {"", ~s|<style>rect { fill: image-set("https://example.com/x.png" 1x); }</style>|},
            {"", ~s|<style>rect { fill: src("https://example.com/x"); }</style>|},
            {"", ~s|<style>@font-face { font-family: x; }</style>|},
            {"", ~s|<rect style="fill: url( https://example.com/x )"/>|},
            # Elements with no namespace, an unknown attribute, xml:base.
            {"", ~s|<g xmlns=""><script>alert(1)</script></g>|},
            {"", ~s|<rect formaction="https://example.com"/>|},
            {"", ~s|<g xml:base="https://example.com/"><use href="#a"/></g>|},
            # A picture written in that is over the size limits.
            {"", ~s|<image href="data:image/gif;base64,#{Base.encode64(gif(4000, 10))}"/>|},
            {"", ~s|<image href="data:image/png;base64,not-a-png"/>|}
          ] do
        svg = ~s(<svg xmlns="http://www.w3.org/2000/svg" #{attrs} viewBox="0 0 8 8">#{body}</svg>)
        assert {:error, text} = IconImage.check(svg), body
        assert text =~ "the SVG holds", body
      end
    end

    test "what is not well-formed, or comes after the root, is refused" do
      for svg <- [
            ~s(<svg xmlns="http://www.w3.org/2000/svg"><rect></svg>),
            @svg <> "<script>alert(1)</script>",
            @svg <> @svg,
            ~s(<?xml version="1.0" encoding="UTF-16"?>) <> @svg,
            ~s(<svg viewBox="0 0 8 8"><rect/></svg>)
          ] do
        assert {:error, _} = IconImage.check(svg), svg
      end
    end

    test "many comments before the root neither raise nor take long" do
      # The first version's start pattern raised once PCRE's match limit
      # was reached, at about 800 comments.
      comments = String.duplicate("<!---->", 60_000)

      {time, result} = :timer.tc(fn -> IconImage.check(comments <> "x") end)
      assert {:error, _} = result
      assert time < 2_000_000

      assert {:ok, %{width: 32}} = IconImage.check(comments <> @svg)
    end

    test "the size comes from the root, not from a comment before it" do
      svg = ~s(<!-- <svg width="999" height="999"> -->) <> @svg
      assert {:ok, %{width: 32, height: 32}} = IconImage.check(svg)

      assert {:ok, %{width: 24, height: 12}} =
               IconImage.check(
                 ~s(<svg xmlns="http://www.w3.org/2000/svg" width="24px" height="12"><rect/></svg>)
               )
    end

    test "a favicon as drawing programs and sites write them passes" do
      inkscape = """
      <?xml version="1.0" encoding="UTF-8" standalone="no"?>
      <!-- Created with Inkscape (http://www.inkscape.org/) -->
      <svg
         xmlns:dc="http://purl.org/dc/elements/1.1/"
         xmlns:cc="http://creativecommons.org/ns#"
         xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"
         xmlns:svg="http://www.w3.org/2000/svg"
         xmlns="http://www.w3.org/2000/svg"
         xmlns:sodipodi="http://sodipodi.sourceforge.net/DTD/sodipodi-0.dtd"
         xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape"
         width="32" height="32" viewBox="0 0 32 32" version="1.1" id="svg8"
         inkscape:version="1.0" sodipodi:docname="favicon.svg">
        <sodipodi:namedview id="base" pagecolor="#ffffff" inkscape:zoom="1.4"/>
        <metadata id="metadata5"><rdf:RDF><cc:Work rdf:about="">
          <dc:format>image/svg+xml</dc:format>
          <dc:type rdf:resource="http://purl.org/dc/dcmitype/StillImage"/>
        </cc:Work></rdf:RDF></metadata>
        <g inkscape:label="Layer 1" inkscape:groupmode="layer" id="layer1">
          <svg:circle style="fill:#c0392b;fill-opacity:1;stroke:none" cx="16" cy="16" r="12"/>
        </g>
      </svg>
      """

      assert {:ok, %{width: 32}} = IconImage.check(inkscape)

      dark = """
      <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
        <style>
          path { fill: #000; transform: rotate(0deg) }
          @media (prefers-color-scheme: dark) { path { fill: hsl(0 0% 100%); } }
        </style>
        <path d="M4 4h24v24H4z" data-name="square" aria-hidden="true"/>
        <circle cx="16" cy="16" r="4" fill="var(--x, rgb(1, 2, 3))">
          <animate attributeName="r" values="4;6;4" dur="2s" repeatCount="indefinite"/>
        </circle>
      </svg>
      """

      assert {:ok, %{width: 32}} = IconImage.check(dark)
    end

    test "text that is not an SVG is refused" do
      assert {:error, _} = IconImage.check("<html><svg></svg></html>")
      assert {:error, _} = IconImage.check(<<0xFF, 0xFE>> <> @svg)
    end
  end
end
