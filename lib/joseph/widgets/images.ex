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
  and must each be at most `max_image_side` pixels; its size at most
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
                {:ok,
                 %{
                   "type" => type,
                   "bytes" => byte_size(bytes),
                   "width" => width,
                   "height" => height,
                   "sha256" => digest(bytes)
                 }}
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

  # Where the bytes come from ------------------------------------------------------

  @doc """
  Reads the image a source names. `source` is a files area's address,
  `/files/<task id>/<path>` or the same with this server's scheme and host
  in front, or, when `scope` is `{:task, id}`, a path in that task's own
  files area. `{:task, id}` may name only that task's files area; `:any`
  may name any. Returns `{:ok, bytes}` or `{:error, text}`.
  """
  def read_source(source, scope, limits) when is_binary(source) do
    max = Keyword.fetch!(limits, :max_image_bytes)

    with {:ok, session_id, segments} <- locate(source, scope),
         :ok <- allowed(session_id, scope) do
      read(session_id, segments, max)
    end
  end

  def read_source(_source, _scope, _limits),
    do:
      {:error,
       "expected the address of a file in a files area, such as /files/<task id>/chart.png"}

  defp locate(source, scope) do
    uri = URI.parse(source)

    cond do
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

  # The file is opened and checked by `Files.open/2`, and read from that
  # handle, never more than the limit and a byte, so neither a link put in
  # its place nor a file that grows gets past the checks.
  defp read(session_id, segments, max) do
    case Files.open(session_id, segments) do
      {:ok, %{size: size} = file} when size > max ->
        Files.close(file)
        {:error, "the file is #{size} bytes, over the limit of #{max}"}

      {:ok, file} ->
        try do
          case Files.read(file, max) do
            {:ok, bytes} ->
              {:ok, bytes}

            {:error, :too_large} ->
              {:error, "the file is over the limit of #{max} bytes"}

            {:error, reason} ->
              {:error, "the file cannot be read: #{:file.format_error(reason)}"}
          end
        after
          Files.close(file)
        end

      :error ->
        {:error, "there is no such file in the files area (links are not followed)"}
    end
  end
end
