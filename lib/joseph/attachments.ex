defmodule Joseph.Attachments do
  @moduledoc """
  Files the user attaches to a message, and how a message says which files
  came with it.

  ## Where they are

  Each file is in the uploads location (`Joseph.Paths.get(:uploads)`), in a
  folder of its own named after the attachment's id, which is a random
  UUID: `<uploads>/<id>/<stored name>`. The location is apart from every
  workspace, so a task never finds an attachment inside the repository it
  works on and cannot commit one by accident. `store/4` refuses to write
  when the location has been put inside the workspaces, the scratch areas
  or a listed repository.

  The browser's name for a file is never used as a path. `display_name/1`
  keeps its last part, without control characters, for people to read.
  `safe_name/1` makes the name on disk from that: letters, digits, `.`,
  `_` and `-` only, no leading dot, and not too long. Two files with the
  same name are in two folders, so neither replaces the other. A folder is
  made with mode 0700 and a file with mode 0600: the server and the
  agents, which run as the same user, can read it, and nothing can run it.

  A row in `attachments` records each file. The type in it is the server's
  own finding (`content_type/2`), from the first bytes of the file and the
  extension of its name.

  They are kept until someone deletes them. Nothing removes them when a
  session is archived, because the conversation still shows them.

  A file that is still uploading, or waiting for its message to be sent,
  is in `<uploads>/.staging`, which only the server's user can enter
  (`JosephWeb.AttachmentWriter`). It is removed when its message is sent or
  the page that uploaded it goes away.

  ## How a message carries them

  `prepare/1` is applied to every input on its way to a session
  (`Joseph.Sessions.send_input/2`). It appends a block to the text, which
  lists each file with its id, name, type, size and absolute path:

      <joseph-attachments count="1">
      The Joseph server added this block. It lists the files the user attached.
      1. id: 0b0f6c0e-6a0d-4b7e-9a52-3f0c1b2a4d5e
         name: "Login page.png"
         type: image/png
         size: 48213 bytes (47.1 kB)
         path: /var/lib/joseph/uploads/0b0f6c0e-6a0d-4b7e-9a52-3f0c1b2a4d5e/Login_page.png
      </joseph-attachments>

  Only the server writes that block. In the text of every input, from
  whoever it comes, `<joseph-attachments` and `</joseph-attachments` are
  rewritten with `&lt;` for the `<` (`escape/1`), so text that was typed
  or pasted cannot contain one. A name in the block is a JSON string with
  `<` and `>` written as escapes, for the same reason.

  Joseph passes attachments on by id, with the `attachments` argument of
  `start_task` and `send_to_task`. `fetch_for/2` takes only the ids that
  came with a message to the calling session.
  """

  import Ecto.Query

  alias Joseph.Attachments.Attachment
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces

  @megabyte 1024 * 1024

  # The pictures a browser shows safely as they are. Anything else is
  # handed over as a download.
  @inline ~w(image/png image/jpeg image/gif image/webp image/avif)

  @name_length 255
  @stored_length 100

  # The start of the block's tags and of a peer message's envelope, with
  # any spacing, Unicode's and the invisible characters included, as in
  # `Joseph.Messages.escape_tags/1`.
  @tag Regex.compile!(
         "<(?=[\\s\\p{Z}\\p{Cf}]*/?[\\s\\p{Z}\\p{Cf}]*" <>
           Enum.map_join(String.graphemes("joseph-"), "\\p{Cf}*", &Regex.escape/1) <>
           "\\p{Cf}*(?:attachments|message))",
         "iu"
       )

  ## Limits

  @doc """
  The limits on what a message may carry, from `config :joseph, :uploads`:
  `:max_file_size` in bytes, `:max_files` for one message, and `:accept`,
  which is `:any` or a list of extensions such as `.png`.
  """
  def limits do
    config = Application.get_env(:joseph, :uploads, [])

    %{
      max_file_size: config[:max_file_size] || 25 * @megabyte,
      max_files: config[:max_files] || 10,
      accept: config[:accept] || :any
    }
  end

  @doc "Whether one message may carry `count` files: `:ok` or `{:error, {:too_many, count, max}}`."
  def check_count(count) when is_integer(count) do
    max = limits().max_files
    if count <= max, do: :ok, else: {:error, {:too_many, count, max}}
  end

  ## Storing

  @doc "The uploads location."
  def root, do: Path.expand(Paths.get(:uploads))

  @doc "The absolute path of an attachment's file."
  def path(%Attachment{id: id, stored_name: stored_name}), do: path(id, stored_name)
  def path(id, stored_name), do: Path.join([root(), id, stored_name])

  @doc "Where a file is held while it uploads and until its message is sent."
  def staging_dir, do: Path.join(root(), ".staging")

  @doc """
  Makes `staging_dir/0` ready: there, and open to the server's user alone.
  The first call after the server starts also removes what an earlier run
  left in it, which is anything last written before this one began.
  """
  def prepare_staging do
    dir = staging_dir()

    with :ok <- file(File.mkdir_p(dir)),
         :ok <- file(File.chmod(dir, 0o700)) do
      unless :persistent_term.get({__MODULE__, :staging_swept}, false) do
        :persistent_term.put({__MODULE__, :staging_swept}, true)
        sweep_staging(dir)
      end

      :ok
    end
  end

  defp sweep_staging(dir) do
    {uptime, _since_last_call} = :erlang.statistics(:wall_clock)
    started = System.os_time(:second) - div(uptime, 1000)

    for name <- File.ls!(dir),
        path = Path.join(dir, name),
        {:ok, %File.Stat{type: :regular, mtime: mtime}} <- [File.lstat(path, time: :posix)],
        mtime < started do
      File.rm(path)
    end

    :ok
  end

  @doc """
  Takes the file at `source` as an attachment to a message for the session
  `session_id`. `client_name` is the name the browser gave. `opts` may
  carry the `:device` that sent it.

  The file is copied, so `source` may be a temporary file. Returns
  `{:ok, attachment}`, or `{:error, reason}` where `reason` is
  `{:too_large, size, max}`, `{:type_refused, extension}`,
  `{:uploads_inside, dir}` or `{:file, posix}`. Nothing is left behind
  when it fails.
  """
  def store(session_id, source, client_name, opts \\ []) do
    limits = limits()
    name = display_name(client_name)
    stored_name = safe_name(name)
    id = Ecto.UUID.generate()
    dir = Path.join(root(), id)
    dest = Path.join(dir, stored_name)

    result =
      with :ok <- check_location(),
           {:ok, size} <- regular_size(source),
           :ok <- check_size(size, limits),
           :ok <- check_type(name, limits.accept),
           :ok <- file(File.mkdir_p(root())),
           :ok <- file(File.mkdir(dir)),
           :ok <- file(File.chmod(dir, 0o700)),
           :ok <- file(File.cp(source, dest)),
           :ok <- file(File.chmod(dest, 0o600)) do
        Repo.insert(%Attachment{
          id: id,
          session_id: session_id,
          name: name,
          stored_name: stored_name,
          content_type: content_type(dest, stored_name),
          size: size,
          device: opts[:device]
        })
      end

    with {:error, _reason} <- result do
      File.rm_rf(dir)
      result
    end
  end

  defp regular_size(source) do
    case File.lstat(source) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size}
      {:ok, _other} -> {:error, {:file, :einval}}
      {:error, reason} -> {:error, {:file, reason}}
    end
  end

  defp check_size(size, %{max_file_size: max}) when size > max,
    do: {:error, {:too_large, size, max}}

  defp check_size(_size, _limits), do: :ok

  defp check_type(_name, :any), do: :ok

  defp check_type(name, accept) when is_list(accept) do
    extension = name |> Path.extname() |> String.downcase()

    if extension in Enum.map(accept, &String.downcase/1),
      do: :ok,
      else: {:error, {:type_refused, extension}}
  end

  defp file(:ok), do: :ok
  defp file({:error, reason}), do: {:error, {:file, reason}}

  @doc """
  Whether the uploads location is somewhere a task could commit from or
  the server would sweep: `:ok`, or `{:error, {:uploads_inside, dir}}`
  when it is inside the workspaces, the scratch areas or a listed
  repository.
  """
  def check_location do
    root = root()

    repos = for %{name: name} <- Workspaces.repos("mixed"), do: Workspaces.repo_path(name)

    [Paths.get(:workspaces), Paths.get(:scratch) | repos]
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&Path.expand/1)
    |> Enum.find(&(root == &1 or String.starts_with?(root, &1 <> "/")))
    |> case do
      nil -> :ok
      dir -> {:error, {:uploads_inside, dir}}
    end
  end

  @doc """
  The name of a file as people read it: the last part of what the browser
  sent, without control characters, and no longer than #{@name_length}
  characters. It is shown and written into messages, and never used as a
  path.
  """
  def display_name(client_name) when is_binary(client_name) do
    client_name
    |> scrub()
    # Control and format characters, among them the null byte, line breaks
    # and the marks that reverse the direction of text.
    |> String.replace(~r/\p{C}/u, "")
    |> String.split(["/", "\\"])
    |> List.last()
    |> String.trim()
    |> shorten()
    |> case do
      "" -> "file"
      name -> name
    end
  end

  def display_name(_client_name), do: "file"

  # A name that is too long loses its middle and keeps its extension.
  defp shorten(name) do
    if String.length(name) <= @name_length do
      name
    else
      extension =
        case Path.extname(name) do
          extension when byte_size(extension) in 2..16 -> extension
          _ -> ""
        end

      String.slice(name, 0, @name_length - String.length(extension)) <> extension
    end
  end

  # Bytes that are not text become an underscore.
  defp scrub(name) do
    if String.valid?(name),
      do: name,
      else:
        name |> String.chunk(:valid) |> Enum.map_join(&if(String.valid?(&1), do: &1, else: "_"))
  end

  @doc """
  The name a file is given on disk, made from its display name: ASCII
  letters, digits, `.`, `_` and `-`, anything else becoming `_`. It never
  begins with a dot or a dash, is never empty and is no longer than
  #{@stored_length} bytes, with the extension kept.
  """
  def safe_name(name) when is_binary(name) do
    cleaned =
      name
      |> display_name()
      |> String.replace(~r/[^A-Za-z0-9._-]/u, "_")
      |> String.replace(~r/_{2,}/, "_")
      |> String.replace(~r/\.{2,}/, ".")
      |> String.replace(~r/[._-]+\z/, "")

    # Anything else after the last dot is part of the name.
    extension =
      case Path.extname(cleaned) do
        "." <> letters = extension ->
          if letters =~ ~r/\A[A-Za-z0-9]{1,15}\z/, do: extension, else: ""

        _ ->
          ""
      end

    base =
      cleaned
      |> String.replace_suffix(extension, "")
      |> String.replace(~r/\A[._-]+/, "")
      |> binary_part_up_to(@stored_length - byte_size(extension))
      |> String.replace(~r/[._-]+\z/, "")

    if base == "", do: "file" <> extension, else: base <> extension
  end

  # The name is ASCII by now, so a byte is a character.
  defp binary_part_up_to(text, length),
    do: binary_part(text, 0, min(byte_size(text), max(length, 0)))

  @doc """
  The type of the file at `path`, as the server finds it. A picture is
  known by its first bytes, whatever it is called. A file that is called a
  picture and does not begin as one is `application/octet-stream`. Anything
  else goes by the extension of `stored_name`.
  """
  def content_type(path, stored_name) do
    by_name = MIME.from_path(stored_name)

    case sniff(path) do
      nil -> if by_name in @inline, do: "application/octet-stream", else: by_name
      type -> type
    end
  end

  defp sniff(path) do
    with {:ok, file} <- File.open(path, [:read, :binary]) do
      head = IO.binread(file, 16)
      File.close(file)
      magic(head)
    else
      _ -> nil
    end
  end

  defp magic(<<0x89, "PNG\r\n", 0x1A, "\n", _::binary>>), do: "image/png"
  defp magic(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  defp magic(<<"GIF87a", _::binary>>), do: "image/gif"
  defp magic(<<"GIF89a", _::binary>>), do: "image/gif"
  defp magic(<<"RIFF", _::binary-size(4), "WEBP", _::binary>>), do: "image/webp"

  defp magic(<<_::binary-size(4), "ftyp", brand::binary-size(4), _::binary>>)
       when brand in ["avif", "avis"],
       do: "image/avif"

  defp magic(_head), do: nil

  @doc "Whether a browser may show a file of this type in place, as it is."
  def inline?(content_type), do: content_type in @inline

  @doc """
  Whether a file of this type is shown as a picture in the conversation.
  An SVG is, because an `img` element runs nothing in it, though the file
  itself is only ever handed over as a download.
  """
  def image?(content_type), do: inline?(content_type) or content_type == "image/svg+xml"

  ## Reading

  def get(id) do
    with {:ok, id} <- Ecto.UUID.cast(id), do: Repo.get(Attachment, id)
  end

  @doc "The attachments sent to the session `session_id`, oldest first."
  def list(session_id) do
    Repo.all(
      from a in Attachment,
        where: a.session_id == ^session_id,
        order_by: [a.inserted_at, a.id]
    )
  end

  @doc """
  The folders of the files attached to the messages the agent of the
  session `session_id` has been given, whether the user attached them
  there or Joseph passed them on, oldest first. A harness that limits
  what its agent may reach lets it reach these and no other uploads.

  Only messages the agent has in hand count (`sent` or `delivered`), and
  with `delivering:` the number of the input being handed over with this
  launch. A message still queued gives its files no access, since it may
  be cancelled before the agent gets it, and nothing takes back a folder
  given to an agent that is running; nor does one that was cancelled or
  never delivered. Files on a message given later are reached through the
  harness's own prompt for a path.
  """
  def folders_for(session_id, opts \\ []) do
    given = dynamic([_e, i], i.state in ["sent", "delivered"])

    given =
      case Keyword.get(opts, :delivering) do
        seq when is_integer(seq) -> dynamic([_e, i], ^given or i.seq == ^seq)
        _ -> given
      end

    Repo.all(
      from e in Joseph.Sessions.Event,
        join: i in Joseph.Sessions.Input,
        on:
          i.session_id == e.session_id and
            i.seq == fragment("json_extract(?, '$.input_seq')", e.payload),
        where:
          e.session_id == ^session_id and e.type == "input_queued" and
            fragment("json_extract(?, '$.attachments') IS NOT NULL", e.payload) and
            i.state not in ["cancelled", "undelivered"],
        where: ^given,
        order_by: e.seq,
        select: e.payload
    )
    |> Enum.flat_map(fn payload ->
      for %{"id" => id} <- List.wrap(payload["attachments"]),
          {:ok, id} <- [Ecto.UUID.cast(id)],
          do: Path.join(root(), id)
    end)
    |> Enum.uniq()
  end

  @doc """
  The attachment a request for `/uploads/<id>/<name>` may be given, with
  the path of its file: `{:ok, attachment, path}` or `:error`.

  The id has to be a UUID and the name the one the server stored the file
  under, so nothing in the address is used as a path. Only a regular file
  in a real folder is given.
  """
  def resolve(id, name) when is_binary(id) and is_binary(name) do
    with %Attachment{stored_name: ^name} = attachment <- get(id),
         path = path(attachment),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(Path.dirname(path)),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path) do
      {:ok, attachment, path}
    else
      _ -> :error
    end
  end

  def resolve(_id, _name), do: :error

  @doc "Whether the attachment's file is still on the server."
  def present?(%Attachment{} = attachment) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path(attachment)))
  end

  @doc """
  The attachments `caller` may pass on, from the `ids` it gave: the ones
  that came with a message to `caller` itself. `nil` is no attachments.

  Returns `{:ok, attachments}` in the order of `ids`, or `{:error, reason}`
  where `reason` is `:invalid_attachments` for something that is not a
  list of ids, `{:unknown_attachments, ids}` for ids that are not of this
  conversation, or `{:attachments_gone, names}` for files that have been
  deleted since.
  """
  def fetch_for(_caller, nil), do: {:ok, []}

  def fetch_for(%Session{id: session_id}, ids) when is_list(ids) do
    if Enum.all?(ids, &is_binary/1) do
      ids = ids |> Enum.map(&String.trim/1) |> Enum.uniq()
      cast = for id <- ids, {:ok, uuid} <- [Ecto.UUID.cast(id)], into: %{}, do: {id, uuid}

      found =
        Repo.all(
          from a in Attachment,
            where: a.id in ^Map.values(cast) and a.session_id == ^session_id
        )
        |> Map.new(&{&1.id, &1})

      attachments = for id <- ids, attachment = found[cast[id]], do: attachment

      cond do
        length(attachments) < length(ids) ->
          {:error, {:unknown_attachments, Enum.reject(ids, &is_map_key(found, cast[&1]))}}

        gone = Enum.reject(attachments, &present?/1) |> Enum.map(& &1.name) |> nonempty() ->
          {:error, {:attachments_gone, gone}}

        true ->
          {:ok, attachments}
      end
    else
      {:error, :invalid_attachments}
    end
  end

  def fetch_for(_caller, _ids), do: {:error, :invalid_attachments}

  defp nonempty([]), do: nil
  defp nonempty(list), do: list

  ## Deleting

  @doc "Deletes attachments: their files, their folders and their rows."
  def discard(attachments) when is_list(attachments) do
    for %Attachment{id: id} = attachment <- attachments do
      File.rm_rf(Path.join(root(), id))
      Repo.delete(attachment, allow_stale: true)
    end

    :ok
  end

  ## In a message

  @doc """
  Makes an input ready for a session. The `:body` in `attrs` is the text
  somebody wrote, and `:attachments` the files that go with it, if any.

  The body that comes back is what the agent is given: the text with any
  imitation of the block taken out of it (`escape/1`), then the block for
  the attachments. When that differs from the text, the text is kept under
  `:text`, and `:attachments` becomes a list of plain maps, both of which
  the session's `input_queued` event records (`payload/2`).
  """
  # A peer's message is the server's envelope, whose body
  # `Joseph.Messages` has escaped already, so the envelope stays whole.
  def prepare(%{message_id: id} = attrs) when is_integer(id), do: attrs

  def prepare(%{body: text} = attrs) when is_binary(text) do
    attachments = for %Attachment{} = attachment <- List.wrap(attrs[:attachments]), do: attachment
    body = compose(text, attachments)

    attrs = %{attrs | body: body}
    attrs = if body == text, do: attrs, else: Map.put(attrs, :text, text)
    Map.put(attrs, :attachments, Enum.map(attachments, &summary/1))
  end

  def prepare(attrs), do: attrs

  @doc "Adds what `prepare/1` kept to the payload of an `input_queued` event."
  def payload(payload, attrs) do
    payload = if is_binary(attrs[:text]), do: Map.put(payload, :text, attrs[:text]), else: payload

    case attrs[:attachments] do
      [_ | _] = attachments -> Map.put(payload, :attachments, attachments)
      _ -> payload
    end
  end

  @doc "What an event records of an attachment."
  def summary(%Attachment{} = attachment) do
    %{
      id: attachment.id,
      name: attachment.name,
      stored_name: attachment.stored_name,
      content_type: attachment.content_type,
      size: attachment.size,
      path: path(attachment)
    }
  end

  @doc "`text` as an agent is given it, with the block for `attachments` after it."
  def compose(text, []), do: escape(text)

  def compose(text, attachments) do
    case String.trim(text) do
      "" -> block(attachments)
      _ -> escape(text) <> "\n\n" <> block(attachments)
    end
  end

  @doc """
  `text` with every `<joseph-attachments` and `</joseph-attachments` in it
  rewritten to begin `&lt;`, so that nothing in it opens or closes a block,
  and the same for `<joseph-message`, the envelope of a peer's message
  (`Joseph.Messages`), so that no input can pass for one. Unicode white
  space and invisible characters such as U+200B count as spacing, as in
  `Joseph.Messages.escape_tags/1`.
  """
  def escape(text) when is_binary(text), do: Regex.replace(@tag, text, "&lt;")

  @doc "The block that lists `attachments`, as the moduledoc shows it."
  def block(attachments) do
    items =
      attachments
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {attachment, number} ->
        """
        #{number}. id: #{attachment.id}
           name: #{quoted(attachment.name)}
           type: #{attachment.content_type}
           size: #{attachment.size} bytes (#{size_label(attachment.size)})
           path: #{path(attachment)}\
        """
      end)

    """
    <joseph-attachments count="#{length(attachments)}">
    The Joseph server added this block. It lists the files the user attached.
    #{items}
    </joseph-attachments>\
    """
  end

  # A name is one line of JSON, and cannot close the block.
  defp quoted(name) do
    name |> Jason.encode!() |> String.replace("<", "\\u003c") |> String.replace(">", "\\u003e")
  end

  @doc "A size in bytes in a few characters, such as `47.1 kB` or `25 MB`."
  def size_label(bytes) when bytes < 1024, do: "#{bytes} B"
  def size_label(bytes) when bytes < @megabyte, do: "#{tenths(bytes / 1024)} kB"
  def size_label(bytes), do: "#{tenths(bytes / @megabyte)} MB"

  # One decimal place, and none when it would be a nought.
  defp tenths(number) do
    rounded = Float.round(number, 1)
    if rounded == Float.round(rounded), do: "#{round(rounded)}", else: "#{rounded}"
  end

  @doc "The address of an attachment's file in the web app, as a path."
  def url_path(id, stored_name), do: "/uploads/#{id}/#{stored_name}"
end
