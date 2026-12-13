defmodule Joseph.ImageFixtures do
  @moduledoc """
  Small images for the tests of widget pictures. `png/3` and `gif/2` make
  real files a browser can show; the JPEG and WebP ones carry only the
  header that tells their type and size.
  """

  @doc """
  A real RGB PNG of `width` by `height`, coloured by `pixel.(x, y)`, which
  gives `{r, g, b}` (a gradient by default).
  """
  def png(width, height, pixel \\ &gradient/2) do
    rows =
      for y <- 0..(height - 1), into: <<>> do
        line = for x <- 0..(width - 1), into: <<>>, do: rgb(pixel.(x, y))
        <<0>> <> line
      end

    header = <<width::32, height::32, 8, 2, 0, 0, 0>>

    <<0x89, "PNG\r\n", 0x1A, "\n">> <>
      chunk("IHDR", header) <> chunk("IDAT", :zlib.compress(rows)) <> chunk("IEND", "")
  end

  defp rgb({r, g, b}), do: <<r, g, b>>

  defp gradient(x, y), do: {rem(x * 3, 256), rem(y * 3, 256), 160}

  defp chunk(type, data),
    do: <<byte_size(data)::32>> <> type <> data <> <<:erlang.crc32(type <> data)::32>>

  @doc "A one-colour GIF of `width` by `height`, which a browser can show."
  def gif(width \\ 1, height \\ 1) do
    <<"GIF89a", width::little-16, height::little-16, 0x80, 0, 0, 255, 255, 255, 0, 0, 0, 0x2C,
      0::16, 0::16, width::little-16, height::little-16, 0, 2, 2, 0x4C, 0x01, 0, 0x3B>>
  end

  @doc "The start of a baseline JPEG of `width` by `height`, after an APP0 segment."
  def jpeg(width, height) do
    app0 = <<"JFIF", 0, 1, 1, 0, 0, 1, 0, 1, 0, 0>>

    <<0xFF, 0xD8, 0xFF, 0xE0, byte_size(app0) + 2::16>> <>
      app0 <> <<0xFF, 0xC0, 17::16, 8, height::16, width::16, 3>> <> :binary.copy(<<0>>, 9)
  end

  @doc "The start of a WebP of `width` by `height`, in the `kind` of its first chunk."
  def webp(width, height, kind \\ :lossy)

  def webp(width, height, :lossy) do
    riff(
      "VP8 " <>
        <<10::little-32, 0, 0, 0, 0x9D, 0x01, 0x2A, width::little-16, height::little-16>>
    )
  end

  def webp(width, height, :lossless) do
    bits = Bitwise.bor(width - 1, Bitwise.bsl(height - 1, 14))
    riff("VP8L" <> <<5::little-32, 0x2F, bits::little-32>>)
  end

  def webp(width, height, :extended) do
    riff("VP8X" <> <<10::little-32, 0, 0::24, width - 1::little-24, height - 1::little-24>>)
  end

  defp riff(body), do: "RIFF" <> <<byte_size(body) + 4::little-32>> <> "WEBP" <> body

  @doc "An SVG picture, which is never taken."
  def svg,
    do:
      ~s|<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><script>alert(1)</script></svg>|
end
