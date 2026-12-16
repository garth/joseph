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
  could run or fetch anything, as `Joseph.Workspaces.IconSvg` checks with
  an XML parser and allow-lists. Nothing is taken out of an SVG to make
  it pass: it passes as it is or it is refused. The web app also shows an
  icon only in an `<img>`, where an SVG runs no script anyway, and
  `JosephWeb.WorkspaceIconController` sends it with a sandbox and no
  sources allowed, in case a browser opens it as a page.

  An ICO's bitmap must hold all the pixels its header promises.
  """

  alias Joseph.Widgets.Images
  alias Joseph.Workspaces.IconSvg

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

  @doc """
  Checks the bytes of a PNG, JPEG, WebP or GIF picture as `check/1` does,
  for one written into an SVG icon: no ICO and no SVG.
  """
  def check_raster(bytes) when is_binary(bytes) and byte_size(bytes) > 0 do
    case Images.sniff(bytes) do
      {:ok, type, width, height} -> raster(type, bytes, width, height)
      :error -> {:error, "it is not a PNG, JPEG, WebP or GIF picture"}
    end
  end

  def check_raster(_bytes), do: {:error, "it is empty"}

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

  defp other(bytes), do: svg(bytes)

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

        <<header::little-32, w::little-signed-32, h::little-signed-32, _planes::little-16,
          bpp::little-16, compression::little-32, _::binary-size(12), colours::little-32,
          _::binary>>
        when header in [40, 108, 124] and w in 1..256 and h in 2..512 and
               bpp in [1, 4, 8, 16, 24, 32] and compression in [0, 3] ->
          if byte_size(data) >= bitmap_bytes(header, w, div(h, 2), bpp, compression, colours),
            do: {:cont, {:ok, [entry | acc]}},
            else: {:halt, :error}

        _ ->
          {:halt, :error}
      end
    end)
  end

  # The bytes a bitmap in an ICO needs: its header, the colour masks of a
  # 40-byte header with bit fields, its palette and its pixels. The
  # transparency mask after the pixels is not required, as browsers draw
  # a 32-bit picture without it.
  defp bitmap_bytes(header, width, height, bpp, compression, colours) do
    masks = if compression == 3 and header == 40, do: 12, else: 0

    palette =
      cond do
        bpp > 8 -> 0
        colours in 1..256 -> colours * 4
        true -> Bitwise.bsl(1, bpp) * 4
      end

    stride = div(width * bpp + 31, 32) * 4
    header + masks + palette + stride * height
  end

  # SVG ----------------------------------------------------------------------

  defp svg(bytes) do
    case IconSvg.check(bytes) do
      {:ok, %{width: width, height: height}} ->
        {:ok, %{type: "image/svg+xml", data: bytes, width: width, height: height}}

      {:error, why} ->
        {:error, "the SVG holds #{why}, which an icon may not"}

      :not_svg ->
        {:error, "the file is not a PNG, JPEG, WebP, GIF, ICO or SVG image"}
    end
  end
end
