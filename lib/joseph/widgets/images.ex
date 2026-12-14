defmodule Joseph.Widgets.Images do
  @moduledoc """
  Pictures in widgets: the checks on an image's bytes and name, and where
  the bytes may come from.

  A widget's images are kept in its own folder, `<id>/images/<name>`, and
  described in `data.json`'s `images` (`Joseph.Widgets.Widget`). They are
  data, like values: they are set with the data writes (`images` in
  `Joseph.Widgets.set_data/3` and `append_data/4`) and outlive a change of
  spec. An `image` node (`Joseph.Widgets.Spec`) names one, literally or
  through a bound value, and the web app serves it to logged-in browsers
  from `/widgets/<id>/images/<name>` (`JosephWeb.WidgetImageController`).

  No picture is ever fetched from another address: the bytes come from a
  file a task put in a files area (`Joseph.Files`), named by its address
  (`/files/<task id>/<path>`, or the same with this server's scheme and
  host in front), and are copied into the widget. A task may name only its
  own files area, and may give a path in it alone; Joseph may name any
  task's. Copying, in place of pointing at the files area, keeps a widget
  whole in the vault: it is backed up, deleted and restored with its
  images, counted against its limits, and it does not lose a picture when
  the task's files are deleted.

  An image is PNG, JPEG, WebP or GIF (animated or not), told by its first
  bytes, never by its name, and never SVG, which can hold script. Its name
  is a lower-case word with the extension of the type its bytes are
  (`radar.png`, `photo.jpg`). Its width and height are read from its header
  and must each be at most `max_image_side` pixels, and every frame of an
  animated GIF or WebP must lie inside them (`frames/4`); its size at most
  `max_image_bytes`, and a widget holds at most `max_images`
  (`Joseph.Widgets.limits/0`). Whatever fails is refused whole, never
  trimmed.
  """

  alias Joseph.Files

  @name ~r/\A[a-z0-9][a-z0-9_-]{0,47}\.(png|jpg|jpeg|webp|gif)\z/
  @types %{
    "image/png" => ~w(png),
    "image/jpeg" => ~w(jpg jpeg),
    "image/webp" => ~w(webp),
    "image/gif" => ~w(gif)
  }

  @doc "The types an image may be."
  def types, do: Map.keys(@types)

  @doc "The pattern of an image's name, for the JSON Schema."
  def name_pattern, do: "^[a-z0-9][a-z0-9_-]{0,47}\\.(png|jpg|jpeg|webp|gif)$"

  @doc "Whether `name` may name an image."
  def name?(name) when is_binary(name), do: Regex.match?(@name, name)
  def name?(_name), do: false

  @doc """
  Checks an image's bytes against its `name` and the limits. Returns
  `{:ok, meta}`, with `meta` the description kept in `data.json`
  (`type`, `bytes`, `width`, `height`, `sha256`), or `{:error, text}`.
  """
  def check(name, bytes, limits) when is_binary(bytes) do
    max_bytes = Keyword.fetch!(limits, :max_image_bytes)
    max_side = Keyword.fetch!(limits, :max_image_side)

    cond do
      not name?(name) ->
        {:error,
         "an image's name is a lower-case letter or digit, then letters, digits, _ and -, " <>
           "with the extension png, jpg, jpeg, webp or gif, such as radar.png"}

      byte_size(bytes) > max_bytes ->
        {:error, "the image is #{byte_size(bytes)} bytes, over the limit of #{max_bytes}"}

      true ->
        case sniff(bytes) do
          {:ok, type, width, height} ->
            cond do
              extension(name) not in @types[type] ->
                {:error,
                 "the file is #{label(type)}, so its name must end in " <>
                   Enum.map_join(@types[type], " or ", &("." <> &1))}

              width < 1 or height < 1 ->
                {:error, "the image has no size"}

              width > max_side or height > max_side ->
                {:error,
                 "the image is #{width} by #{height} pixels; each side may be at most " <>
                   "#{max_side}. Make it smaller"}

              true ->
                case frames(type, bytes, width, height) do
                  {:ok, _count} ->
                    {:ok,
                     %{
                       "type" => type,
                       "bytes" => byte_size(bytes),
                       "width" => width,
                       "height" => height,
                       "sha256" => digest(bytes)
                     }}

                  {:error, text} ->
                    {:error, text}
                end
            end

          :error ->
            {:error,
             "the file is not a PNG, JPEG, WebP or GIF image (SVG and other types are refused)"}
        end
    end
  end

  def check(_name, _bytes, _limits), do: {:error, "expected an image's bytes"}

  @doc "The hex SHA-256 of `bytes`."
  def digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  @doc "The first 16 characters of the digest, which an image's address carries."
  def version(%{"sha256" => sha}) when is_binary(sha),
    do: binary_part(sha, 0, min(16, byte_size(sha)))

  def version(_meta), do: nil

  defp extension(name), do: name |> Path.extname() |> String.trim_leading(".")

  defp label("image/png"), do: "a PNG image"
  defp label("image/jpeg"), do: "a JPEG image"
  defp label("image/webp"), do: "a WebP image"
  defp label("image/gif"), do: "a GIF image"

  @doc """
  Whether `meta`, read back from `data.json`, describes an image as
  `check/3` would.
  """
  def meta?(%{"type" => type, "bytes" => bytes, "width" => w, "height" => h, "sha256" => sha})
      when is_map_key(@types, type) and is_integer(bytes) and bytes > 0 and is_integer(w) and
             w > 0 and is_integer(h) and h > 0 and is_binary(sha),
      do: Regex.match?(~r/\A[0-9a-f]{64}\z/, sha)

  def meta?(_meta), do: false

  # Telling the type ------------------------------------------------------------

  @doc """
  The type of an image from its first bytes, with its width and height:
  `{:ok, type, width, height}` or `:error`.
  """
  def sniff(<<0x89, "PNG\r\n", 0x1A, "\n", _len::32, "IHDR", w::32, h::32, _::binary>>),
    do: {:ok, "image/png", w, h}

  def sniff(<<"GIF8", v, "a", w::little-16, h::little-16, _::binary>>) when v in [?7, ?9],
    do: {:ok, "image/gif", w, h}

  def sniff(<<0xFF, 0xD8, 0xFF, _::binary>> = bytes), do: jpeg(bytes, 2)

  def sniff(<<"RIFF", _size::little-32, "WEBP", rest::binary>>), do: webp(rest)

  def sniff(_bytes), do: :error

  # A JPEG's size is in its first start-of-frame segment. Segments are
  # walked by their lengths from the start; scanning stops at the image
  # data or the end.
  defp jpeg(bytes, at) when at < byte_size(bytes) do
    case binary_part(bytes, at, byte_size(bytes) - at) do
      <<0xFF, 0xFF, _::binary>> ->
        jpeg(bytes, at + 1)

      <<0xFF, marker, _::binary>> when marker in 0xD0..0xD7 or marker == 0x01 ->
        jpeg(bytes, at + 2)

      <<0xFF, marker, _len::16, _precision, h::16, w::16, _::binary>>
      when marker in 0xC0..0xCF and marker not in [0xC4, 0xC8, 0xCC] ->
        {:ok, "image/jpeg", w, h}

      <<0xFF, marker, _::binary>> when marker in [0xD9, 0xDA] ->
        :error

      <<0xFF, _marker, len::16, _::binary>> when len >= 2 ->
        jpeg(bytes, at + 2 + len)

      _ ->
        :error
    end
  end

  defp jpeg(_bytes, _at), do: :error

  defp webp(
         <<"VP8 ", _size::little-32, _tag::binary-3, 0x9D, 0x01, 0x2A, w::little-16, h::little-16,
           _::binary>>
       ),
       do: {:ok, "image/webp", Bitwise.band(w, 0x3FFF), Bitwise.band(h, 0x3FFF)}

  defp webp(<<"VP8L", _size::little-32, 0x2F, bits::little-32, _::binary>>),
    do:
      {:ok, "image/webp", Bitwise.band(bits, 0x3FFF) + 1,
       Bitwise.band(Bitwise.bsr(bits, 14), 0x3FFF) + 1}

  defp webp(
         <<"VP8X", _size::little-32, _flags, _reserved::24, w::little-24, h::little-24,
           _::binary>>
       ),
       do: {:ok, "image/webp", w + 1, h + 1}

  defp webp(_rest), do: :error

  # Frames -------------------------------------------------------------------

  @max_frames 1000

  @doc """
  Walks the frames of an animated GIF or WebP, whose canvas `sniff/1` read
  as `width` by `height`, and checks that each lies inside it, so that no
  frame draws more pixels than the canvas the limits were checked
  against. Some browsers grow a GIF's canvas to fit a first frame larger
  than it. A file whose structure cannot be walked to its end, or with
  more than #{@max_frames} frames, is refused. A PNG and a JPEG have the
  size their header says. Returns `{:ok, frames}` or `{:error, text}`.
  """
  def frames(type, bytes, width, height)

  def frames("image/gif", bytes, width, height) do
    case gif(bytes, width, height) do
      {:ok, count} -> {:ok, count}
      error -> frame_error(error, "GIF")
    end
  end

  def frames("image/webp", bytes, width, height) do
    case webp_frames(bytes, width, height) do
      {:ok, count} -> {:ok, count}
      error -> frame_error(error, "WebP")
    end
  end

  def frames(_type, _bytes, _width, _height), do: {:ok, 1}

  defp frame_error({:error, :outside}, kind),
    do:
      {:error,
       "a frame of the #{kind} lies outside its canvas, so it would draw more than its size says"}

  defp frame_error({:error, :too_many}, kind),
    do: {:error, "the #{kind} has more than #{@max_frames} frames"}

  defp frame_error(_error, kind),
    do: {:error, "the #{kind} is damaged or cut short, so it cannot be checked"}

  # A GIF: the logical screen, its colour table, then extensions and
  # image descriptors, each followed by sub-blocks, to the trailer.
  defp gif(
         <<"GIF8", _v, "a", _w::little-16, _h::little-16, flags, _bg, _aspect, rest::binary>>,
         w,
         h
       ) do
    with {:ok, rest} <- colour_table(rest, flags), do: gif_blocks(rest, w, h, 0)
  end

  defp gif(_bytes, _w, _h), do: {:error, :structure}

  defp gif_blocks(<<0x3B, _::binary>>, _w, _h, frames) when frames > 0, do: {:ok, frames}

  defp gif_blocks(<<0x21, _label, rest::binary>>, w, h, frames) do
    with {:ok, rest} <- sub_blocks(rest), do: gif_blocks(rest, w, h, frames)
  end

  defp gif_blocks(
         <<0x2C, left::little-16, top::little-16, fw::little-16, fh::little-16, flags,
           rest::binary>>,
         w,
         h,
         frames
       ) do
    cond do
      frames >= @max_frames ->
        {:error, :too_many}

      left + fw > w or top + fh > h ->
        {:error, :outside}

      true ->
        with {:ok, <<_min_code_size, rest::binary>>} <- colour_table(rest, flags),
             {:ok, rest} <- sub_blocks(rest) do
          gif_blocks(rest, w, h, frames + 1)
        else
          _ -> {:error, :structure}
        end
    end
  end

  defp gif_blocks(_rest, _w, _h, _frames), do: {:error, :structure}

  defp colour_table(rest, flags) when Bitwise.band(flags, 0x80) != 0 do
    size = 3 * Bitwise.bsl(1, Bitwise.band(flags, 0x07) + 1)

    case rest do
      <<_table::binary-size(^size), rest::binary>> -> {:ok, rest}
      _ -> {:error, :structure}
    end
  end

  defp colour_table(rest, _flags), do: {:ok, rest}

  defp sub_blocks(<<0, rest::binary>>), do: {:ok, rest}
  defp sub_blocks(<<n, _data::binary-size(n), rest::binary>>), do: sub_blocks(rest)
  defp sub_blocks(_rest), do: {:error, :structure}

  # A WebP: its chunks, within the size its RIFF header gives. A simple
  # one is one bitstream; an extended one (VP8X) a canvas with either one
  # bitstream of the canvas's size or animation frames (ANMF), each at an
  # offset inside the canvas and holding a bitstream of the frame's size.
  defp webp_frames(<<"RIFF", size::little-32, "WEBP", rest::binary>>, w, h)
       when size >= 4 and size - 4 <= byte_size(rest) do
    with {:ok, chunks} <- chunks(binary_part(rest, 0, size - 4), []) do
      case chunks do
        [{"VP8X", _} | more] -> extended(more, w, h, 0)
        [{kind, _} | _] when kind in ["VP8 ", "VP8L"] -> {:ok, 1}
        _ -> {:error, :structure}
      end
    end
  end

  defp webp_frames(_bytes, _w, _h), do: {:error, :structure}

  defp chunks(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp chunks(<<kind::binary-4, size::little-32, rest::binary>>, acc)
       when size <= byte_size(rest) do
    <<payload::binary-size(^size), rest::binary>> = rest
    pad = min(rem(size, 2), byte_size(rest))
    <<_pad::binary-size(^pad), rest::binary>> = rest
    chunks(rest, [{kind, payload} | acc])
  end

  defp chunks(_rest, _acc), do: {:error, :structure}

  defp extended([], _w, _h, frames) when frames > 0, do: {:ok, frames}
  defp extended([], _w, _h, _frames), do: {:error, :structure}
  defp extended(_chunks, _w, _h, frames) when frames >= @max_frames, do: {:error, :too_many}

  defp extended([{kind, payload} | rest], w, h, frames) when kind in ["VP8 ", "VP8L"] do
    if bitstream_size(kind, payload) == {w, h},
      do: extended(rest, w, h, frames + 1),
      else: {:error, :outside}
  end

  defp extended(
         [
           {"ANMF",
            <<x::little-24, y::little-24, fw::little-24, fh::little-24, _duration::little-24,
              _flags, data::binary>>}
           | rest
         ],
         w,
         h,
         frames
       ) do
    {fw, fh} = {fw + 1, fh + 1}

    with true <- x * 2 + fw <= w and y * 2 + fh <= h,
         {:ok, inner} <- chunks(data, []),
         [{kind, payload} | _] <- Enum.filter(inner, &(elem(&1, 0) in ["VP8 ", "VP8L"])),
         true <- bitstream_size(kind, payload) == {fw, fh} do
      extended(rest, w, h, frames + 1)
    else
      {:error, _} = error -> error
      _ -> {:error, :outside}
    end
  end

  defp extended([{"ANMF", _payload} | _rest], _w, _h, _frames), do: {:error, :structure}
  defp extended([_other | rest], w, h, frames), do: extended(rest, w, h, frames)

  defp bitstream_size(
         "VP8 ",
         <<_tag::binary-3, 0x9D, 0x01, 0x2A, w::little-16, h::little-16, _::binary>>
       ),
       do: {Bitwise.band(w, 0x3FFF), Bitwise.band(h, 0x3FFF)}

  defp bitstream_size("VP8L", <<0x2F, bits::little-32, _::binary>>),
    do: {Bitwise.band(bits, 0x3FFF) + 1, Bitwise.band(Bitwise.bsr(bits, 14), 0x3FFF) + 1}

  defp bitstream_size(_kind, _payload), do: nil

  # Where the bytes come from ------------------------------------------------------

  @doc """
  Reads the image a source names. `source` is a files area's address,
  `/files/<task id>/<path>` or the same with this server's scheme and host
  in front, or, when `scope` is `{:task, id}`, a path in that task's own
  files area. `{:task, id}` may name only that task's files area; `:any`
  may name any. An address with a user name or password, a query (`?`) or
  a fragment (`#`) is refused, since what is given is kept in the logs.

  At most `max_image_bytes` are read, or fewer when `opts` gives `:max`,
  what is left of the widget's room; the file is opened and read in a
  process of its own within `:timeout` milliseconds
  (`Joseph.Files.read_file/4`). Returns `{:ok, bytes}`, `{:error, text}`,
  or `{:error, :no_room}` when the file is within `max_image_bytes` but
  over `:max`.
  """
  def read_source(source, scope, limits, opts \\ [])

  def read_source(source, scope, limits, opts) when is_binary(source) do
    per_image = Keyword.fetch!(limits, :max_image_bytes)
    max = min(per_image, Keyword.get(opts, :max, per_image))

    with {:ok, session_id, segments} <- locate(source, scope),
         :ok <- allowed(session_id, scope) do
      read(session_id, segments, max, per_image, opts)
    end
  end

  def read_source(_source, _scope, _limits, _opts),
    do:
      {:error,
       "expected the address of a file in a files area, such as /files/<task id>/chart.png"}

  defp locate(source, scope) do
    uri = URI.parse(source)

    cond do
      uri.userinfo != nil or uri.query != nil or uri.fragment != nil ->
        {:error,
         "an address with a user name or password, a query (?) or a fragment (#) is not " <>
           "taken; give the file's address alone"}

      uri.scheme in ["http", "https"] ->
        if origin(uri) == JosephWeb.Endpoint.url(),
          do: files_path(uri.path),
          else:
            {:error,
             "only a file in a files area on this server can be used; nothing is fetched from elsewhere"}

      uri.scheme != nil or uri.host != nil ->
        {:error, "only a file in a files area on this server can be used"}

      String.starts_with?(source, "/files/") ->
        files_path(uri.path)

      match?({:task, _}, scope) ->
        {:task, id} = scope
        with {:ok, segments} <- segments(source, false), do: {:ok, id, segments}

      true ->
        {:error, "give the file's address in its task's files area, /files/<task id>/<path>"}
    end
  end

  defp origin(%URI{} = uri),
    do: URI.to_string(%URI{scheme: uri.scheme, host: uri.host, port: uri.port})

  defp files_path("/files/" <> rest) do
    case String.split(rest, "/", parts: 2) do
      [session_id, path] ->
        with {:ok, segments} <- segments(path, true), do: {:ok, session_id, segments}

      _ ->
        {:error, "the address names no file"}
    end
  end

  defp files_path(_path),
    do: {:error, "the address is not in a files area (/files/<task id>/...)"}

  defp segments(path, encoded?) do
    parts = String.split(path, "/", trim: true)

    decoded =
      if encoded?,
        do: Enum.map(parts, &decode/1),
        else: parts

    if parts == [] or Enum.any?(decoded, &is_nil/1),
      do: {:error, "the address names no file"},
      else: {:ok, decoded}
  end

  defp decode(part) do
    URI.decode(part)
  rescue
    ArgumentError -> nil
  end

  defp allowed(_session_id, :any), do: :ok
  defp allowed(id, {:task, id}), do: :ok

  defp allowed(_session_id, {:task, _id}),
    do: {:error, "a task may use only a file in its own files area"}

  # The file is opened and checked by `Files.open/2` and read from that
  # handle, never more than the limit and a byte, so neither a link put in
  # its place nor a file that grows gets past the checks; and in a process
  # of its own, so that a FIFO put in its place holds nobody.
  defp read(session_id, segments, max, per_image, opts) do
    case Files.read_file(
           session_id,
           segments,
           max,
           Keyword.take(opts, [:timeout, :before_open, :open_timeout])
         ) do
      {:ok, bytes} ->
        {:ok, bytes}

      {:error, {:too_large, size}} when is_integer(size) and size > per_image ->
        {:error, "the file is #{size} bytes, over the limit of #{per_image}"}

      {:error, {:too_large, _size}} when max < per_image ->
        {:error, :no_room}

      {:error, {:too_large, _size}} ->
        {:error, "the file is over the limit of #{per_image} bytes"}

      {:error, :not_found} ->
        {:error, "there is no such file in the files area (links are not followed)"}

      {:error, :timeout} ->
        {:error, "the file could not be read in time"}

      {:error, reason} when is_atom(reason) ->
        {:error, "the file cannot be read: #{:file.format_error(reason)}"}

      {:error, _reason} ->
        {:error, "the file cannot be read"}
    end
  end
end
