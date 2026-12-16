defmodule Joseph.Workspaces.IconImage do
  @moduledoc """
  The checks on a project's icon (`Joseph.Workspaces.Icons`), made on its
  bytes before it is kept.

  An icon is PNG, JPEG, WebP or GIF, as `Joseph.Widgets.Images.sniff/1`
  tells them from their first bytes, an ICO file, or an SVG, and never
  more than `max_bytes/0` bytes or `max_side/0` pixels a side. Whatever
  fails is refused whole.

  An ICO holds one or more pictures. When the largest is a PNG, as in
  most favicons made since 2010, that PNG is kept in place of the ICO, so
  that the browser scales a picture it knows best; otherwise the ICO is
  kept as it is, and the browser picks the size it draws.

  An SVG can hold script, so one is taken only when it holds nothing that
  could run or fetch anything: no `script`, `foreignObject`, `iframe`,
  `embed`, `object`, `a`, `set`, no animation of a link, no event
  attribute (`onload=` and the like), no `javascript:`, no `DOCTYPE` or
  entity, no style sheet that imports another or a `url()` outside the
  file, and no link (`href`) to anything but a place in the file itself
  or a PNG, JPEG, GIF or WebP written into it (`data:`). Nothing is taken
  out of an SVG to make it pass: it passes as it is or it is refused. The
  web app also shows an icon only in an `<img>`, where an SVG runs no
  script anyway, and `JosephWeb.WorkspaceIconController` sends it with a
  sandbox and no sources allowed, in case a browser opens it as a page.
  """

  alias Joseph.Widgets.Images

  @max_bytes 512 * 1024
  @max_side 2048
  # An ICO's directory holds at most this many pictures here.
  @max_ico_entries 64

  @doc "The largest icon, in bytes."
  def max_bytes, do: @max_bytes

  @doc "The longest side of a raster icon, in pixels."
  def max_side, do: @max_side

  @doc "The types an icon may be."
  def types, do: Images.types() ++ ["image/x-icon", "image/svg+xml"]

  @doc """
  Checks the bytes of an icon. Returns `{:ok, %{type:, data:, width:,
  height:}}`, where `data` is what to keep (the PNG inside an ICO, or the
  bytes as they came) and `width` and `height` may be `nil` for an SVG
  that does not say its size, or `{:error, text}`.
  """
  def check(bytes) when is_binary(bytes) do
    cond do
      byte_size(bytes) == 0 ->
        {:error, "the file is empty"}

      byte_size(bytes) > @max_bytes ->
        {:error, "the file is #{byte_size(bytes)} bytes, over the limit of #{@max_bytes}"}

      true ->
        case Images.sniff(bytes) do
          {:ok, type, width, height} -> raster(type, bytes, width, height)
          :error -> other(bytes)
        end
    end
  end

  def check(_bytes), do: {:error, "expected the bytes of an image"}

  defp raster(type, bytes, width, height) do
    cond do
      width < 1 or height < 1 ->
        {:error, "the image has no size"}

      width > @max_side or height > @max_side ->
        {:error,
         "the image is #{width} by #{height} pixels; each side may be at most #{@max_side}"}

      true ->
        case Images.frames(type, bytes, width, height) do
          {:ok, _frames} -> {:ok, %{type: type, data: bytes, width: width, height: height}}
          {:error, text} -> {:error, text}
        end
    end
  end

  defp other(<<0, 0, 1, 0, _::binary>> = bytes), do: ico(bytes)

  defp other(bytes) do
    if svg?(bytes),
      do: svg(bytes),
      else: {:error, "the file is not a PNG, JPEG, WebP, GIF, ICO or SVG image"}
  end

  # ICO ----------------------------------------------------------------------

  defp ico(<<0, 0, 1, 0, count::little-16, rest::binary>> = bytes)
       when count in 1..@max_ico_entries and byte_size(rest) >= count * 16 do
    entries =
      for i <- 0..(count - 1) do
        <<w, h, _colours, _reserved, _planes::little-16, _bpp::little-16, size::little-32,
          offset::little-32>> = binary_part(rest, i * 16, 16)

        %{
          width: if(w == 0, do: 256, else: w),
          height: if(h == 0, do: 256, else: h),
          size: size,
          offset: offset
        }
      end

    with true <- Enum.all?(entries, &(&1.size > 0 and &1.offset + &1.size <= byte_size(bytes))),
         {:ok, entries} <- ico_pictures(entries, bytes) do
      largest = Enum.max_by(entries, &(&1.width * &1.height))

      case largest do
        %{png: png} ->
          check(png)

        _ ->
          {:ok,
           %{type: "image/x-icon", data: bytes, width: largest.width, height: largest.height}}
      end
    else
      _ -> {:error, "the ICO file is damaged or cut short"}
    end
  end

  defp ico(_bytes), do: {:error, "the ICO file is damaged or cut short"}

  # Each picture in an ICO is a PNG or a bitmap without its file header.
  defp ico_pictures(entries, bytes) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      data = binary_part(bytes, entry.offset, entry.size)

      case data do
        <<0x89, "PNG", _::binary>> ->
          case Images.sniff(data) do
            {:ok, "image/png", w, h} ->
              {:cont, {:ok, [%{entry | width: w, height: h} |> Map.put(:png, data) | acc]}}

            _ ->
              {:halt, :error}
          end

        <<header::little-32, w::little-signed-32, h::little-signed-32, _::binary>>
        when header in [40, 108, 124] and w > 0 and w <= 256 and h > 0 and h <= 512 ->
          {:cont, {:ok, [entry | acc]}}

        _ ->
          {:halt, :error}
      end
    end)
  end

  # SVG ----------------------------------------------------------------------

  # The start of an SVG file: a byte-order mark, an XML declaration and
  # comments may come before the root element, which must be `svg`.
  @svg_start ~r/\A(?:\x{FEFF})?\s*(?:<\?xml[^>]*\?>\s*)?(?:<!--.*?-->\s*)*<svg[\s>\/]/su

  defp svg?(bytes), do: String.valid?(bytes) and Regex.match?(@svg_start, bytes)

  # What may never be in an icon's SVG, with the words that say why.
  @svg_refused [
    {~r/<\s*script[\s>\/]/i, "a script"},
    {~r/<\s*foreignObject[\s>\/]/i, "a foreignObject element"},
    {~r/<\s*(?:iframe|embed|object|handler|listener)[\s>\/]/i, "an embedded document"},
    {~r/<\s*a[\s>\/]/i, "a link"},
    {~r/<\s*set[\s>\/]/i, "a set element"},
    {~r/attributeName\s*=\s*["']?\s*(?:xlink:)?href/i, "an animated link"},
    {~r/\son[a-z]+\s*=/i, "an event attribute such as onload"},
    {~r/(?:java|vb)script\s*:/i, "a script address"},
    {~r/data\s*:\s*(?:text|application)\//i, "a document written into it"},
    {~r/<!\s*(?:DOCTYPE|ENTITY)/i, "a DOCTYPE or an entity"},
    {~r/<\?xml-stylesheet/i, "a style sheet from another file"},
    {~r/@import/i, "a style sheet that imports another"}
  ]

  # A link in the file may lead to a place in it, or to a raster picture
  # written into it.
  @href ~r/(?:xlink:)?href\s*=\s*(["'])(.*?)\1/is
  @url ~r/url\(\s*(["']?)(.*?)\1\s*\)/is
  @inline_ok ~r/\A(?:#|data:image\/(?:png|jpeg|gif|webp);base64,)/i

  defp svg(text) do
    refused = Enum.find(@svg_refused, fn {pattern, _why} -> Regex.match?(pattern, text) end)

    links =
      (Regex.scan(@href, text, capture: :all_but_first) ++
         Regex.scan(@url, text, capture: :all_but_first))
      |> Enum.map(fn [_quote, target] -> String.trim(target) end)

    cond do
      refused ->
        {_pattern, why} = refused
        {:error, "the SVG holds #{why}, which an icon may not"}

      Enum.any?(links, &(not Regex.match?(@inline_ok, &1))) ->
        {:error,
         "the SVG refers to another file or address, which an icon may not; " <>
           "only links to places in the file itself are taken"}

      true ->
        {width, height} = svg_size(text)
        {:ok, %{type: "image/svg+xml", data: text, width: width, height: height}}
    end
  end

  # The size the root element gives: its viewBox, or else its width and
  # height when they are plain numbers.
  defp svg_size(text) do
    root =
      case Regex.run(~r/<svg\b[^>]*>/s, text) do
        [root] -> root
        _ -> ""
      end

    view_box =
      case Regex.run(~r/viewBox\s*=\s*["']([^"']*)["']/i, root, capture: :all_but_first) do
        [box] -> box |> String.split(~r/[\s,]+/, trim: true) |> Enum.map(&number/1)
        _ -> []
      end

    case view_box do
      [_x, _y, w, h] when is_number(w) and is_number(h) and w > 0 and h > 0 ->
        {round(w), round(h)}

      _ ->
        {attribute_number(root, "width"), attribute_number(root, "height")}
    end
  end

  defp attribute_number(root, name) do
    case Regex.run(~r/\s#{name}\s*=\s*["']\s*([0-9.]+)(?:px)?\s*["']/, root,
           capture: :all_but_first
         ) do
      [value] -> with n when is_number(n) and n > 0 <- number(value), do: round(n)
      _ -> nil
    end
  end

  defp number(text) do
    case Float.parse(text) do
      {n, ""} -> n
      _ -> nil
    end
  end
end
