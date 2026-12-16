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
        <image href="data:image/png;base64,iVBORw0KGgo="/>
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

    test "text that is not an SVG is refused" do
      assert {:error, _} = IconImage.check("<html><svg></svg></html>")
      assert {:error, _} = IconImage.check(<<0xFF, 0xFE>> <> @svg)
    end
  end
end
