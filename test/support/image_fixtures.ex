defmodule Joseph.ImageFixtures do
  @moduledoc """
  Small images for the tests of widget pictures. `png/4` makes real PNGs
  a browser can show; `file/1` reads the real JPEG, WebP and GIF files in
  `test/support/fixtures/images`, made by real encoders (its README says
  how). `gif/2`, `gif_frames/3`, `jpeg/2` and `webp/3` build files of any
  size by hand, for the checks of sizes and frames: their structure is
  whole, but their image data is not meant to be decoded.
  """

  @dir Path.expand("fixtures/images", __DIR__)

  @doc "The bytes of the real image `name` in `test/support/fixtures/images`."
  def file(name), do: File.read!(Path.join(@dir, name))

  @doc "The names of the real images in `test/support/fixtures/images`."
  def files, do: @dir |> File.ls!() |> Enum.reject(&(&1 == "README.md")) |> Enum.sort()

  @doc """
  A real RGB PNG of `width` by `height`, coloured by `pixel.(x, y)`, which
  gives `{r, g, b}` (a gradient by default). With `compress: :none` the
  pixels are stored, not compressed, so two PNGs of one size have the
  same number of bytes whatever their colours.
  """
  def png(width, height, pixel \\ &gradient/2, opts \\ []) do
    rows =
      for y <- 0..(height - 1), into: <<>> do
        line = for x <- 0..(width - 1), into: <<>>, do: rgb(pixel.(x, y))
        <<0>> <> line
      end

    header = <<width::32, height::32, 8, 2, 0, 0, 0>>

    <<0x89, "PNG\r\n", 0x1A, "\n">> <>
      chunk("IHDR", header) <>
      chunk("IDAT", deflate(rows, Keyword.get(opts, :compress, :default))) <> chunk("IEND", "")
  end

  defp deflate(data, level) do
    z = :zlib.open()

    try do
      :ok = :zlib.deflateInit(z, level)
      compressed = IO.iodata_to_binary(:zlib.deflate(z, data, :finish))
      :zlib.deflateEnd(z)
      compressed
    after
      :zlib.close(z)
    end
  end

  defp rgb({r, g, b}), do: <<r, g, b>>

  defp gradient(x, y), do: {rem(x * 3, 256), rem(y * 3, 256), 160}

  defp chunk(type, data),
    do: <<byte_size(data)::32>> <> type <> data <> <<:erlang.crc32(type <> data)::32>>

  @doc "A one-colour GIF of `width` by `height`, with one frame the size of its canvas."
  def gif(width \\ 1, height \\ 1), do: gif_frames(width, height, [{0, 0, width, height}])

  @doc """
  A GIF whose canvas is `width` by `height`, with a frame for each
  `{left, top, width, height}` in `frames`, each after a graphic control
  extension, and the trailer.
  """
  def gif_frames(width, height, frames) do
    body =
      for {left, top, w, h} <- frames, into: <<>> do
        <<0x21, 0xF9, 4, 0, 10, 0, 0, 0, 0x2C, left::little-16, top::little-16, w::little-16,
          h::little-16, 0, 2, 2, 0x4C, 0x01, 0>>
      end

    <<"GIF89a", width::little-16, height::little-16, 0x80, 0, 0, 255, 255, 255, 0, 0, 0>> <>
      body <> <<0x3B>>
  end

  @doc "The start of a baseline JPEG of `width` by `height`, after an APP0 segment."
  def jpeg(width, height) do
    app0 = <<"JFIF", 0, 1, 1, 0, 0, 1, 0, 1, 0, 0>>

    <<0xFF, 0xD8, 0xFF, 0xE0, byte_size(app0) + 2::16>> <>
      app0 <> <<0xFF, 0xC0, 17::16, 8, height::16, width::16, 3>> <> :binary.copy(<<0>>, 9)
  end

  @doc """
  A WebP of `width` by `height`, in the `kind` of its first chunk, whose
  bitstream holds only the header that gives its size. An `:extended` one
  is a VP8X canvas holding one lossless bitstream of the same size.
  """
  def webp(width, height, kind \\ :lossy)

  def webp(width, height, :lossy) do
    riff(
      "VP8 " <>
        <<10::little-32, 0, 0, 0, 0x9D, 0x01, 0x2A, width::little-16, height::little-16>>
    )
  end

  def webp(width, height, :lossless), do: riff(vp8l(width, height))

  def webp(width, height, :extended) do
    riff(
      "VP8X" <>
        <<10::little-32, 0, 0::24, width - 1::little-24, height - 1::little-24>> <>
        vp8l(min(width, 16_384), min(height, 16_384))
    )
  end

  defp vp8l(width, height) do
    bits =
      Bitwise.bor(
        Bitwise.band(width - 1, 0x3FFF),
        Bitwise.bsl(Bitwise.band(height - 1, 0x3FFF), 14)
      )

    "VP8L" <> <<5::little-32, 0x2F, bits::little-32>> <> <<0>>
  end

  @doc "A WebP of the chunks in `body`, in its RIFF header."
  def riff(body), do: "RIFF" <> <<byte_size(body) + 4::little-32>> <> "WEBP" <> body

  @doc "An SVG picture, which is never taken."
  def svg,
    do:
      ~s|<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><script>alert(1)</script></svg>|
end
