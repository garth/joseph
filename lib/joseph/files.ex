defmodule Joseph.Files do
  @moduledoc """
  A session's files area: a folder where its agent puts what the user
  should be able to open, such as an image, a report or a page. The web
  app serves the folder at `/files/<session id>/` to logged-in browsers.

  The folder is in the files location (`Joseph.Paths.get(:files)`), apart
  from the session's workspace, so nothing is published by accident. The
  agent finds it in `JOSEPH_FILES_DIR` and its address in
  `JOSEPH_FILES_URL`. It outlives the session: an archived task's files can
  still be opened, and still appear where the conversation shows them,
  until the user deletes them from the session's page.
  """

  alias Joseph.Paths
  alias Joseph.VerifiedFile

  @doc "The session's folder, created if it does not exist."
  def dir(session_id), do: Paths.session_dir(:files, session_id)

  @doc "The address of the session's folder, or of the file at `path` in it."
  def url(session_id, path \\ nil) do
    base = JosephWeb.Endpoint.url() <> "/files/" <> session_id
    if path, do: base <> "/" <> encode(path), else: base
  end

  @doc """
  The path of the file at `path` in the session's folder on this server,
  with no scheme or host (`/files/<session id>/<path>`), encoded as in a
  link.
  """
  def route(session_id, path), do: "/files/" <> session_id <> "/" <> encode(path)

  @doc """
  The files in the session's folder, as `%{path: path, size: bytes,
  modified: time}` with `path` relative to the folder, in order of path.
  Links are left out, since they are not served, and so is a file with
  more than one name (a hard link). A session folder that is itself a
  link holds nothing.
  """
  def list(session_id) do
    with {:ok, id} <- session_id(session_id),
         root = Path.join(Paths.get(:files), id),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(root) do
      root |> entries("") |> Enum.sort_by(& &1.path)
    else
      _ -> []
    end
  end

  defp entries(root, relative) do
    case File.ls(Path.join(root, relative)) do
      {:ok, names} ->
        Enum.flat_map(names, fn name ->
          path = Path.join(relative, name)

          case File.lstat(Path.join(root, path), time: :posix) do
            {:ok, %File.Stat{type: :regular, links: 1} = stat} ->
              [%{path: path, size: stat.size, modified: DateTime.from_unix!(stat.mtime)}]

            {:ok, %File.Stat{type: :directory}} ->
              entries(root, path)

            _ ->
              []
          end
        end)

      {:error, _} ->
        []
    end
  end

  @doc """
  The session ID in `text`, only when it is written exactly as the server
  writes one: lower-case hexadecimal in groups of 8, 4, 4, 4 and 12.
  `{:ok, id}` or `:error`.

  `Ecto.UUID.cast/1` takes more than that, upper case and any 16 bytes
  among it, and 16 bytes such as `../../../../tmp/` must never become part
  of a path.
  """
  def session_id(text) when is_binary(text) do
    case Ecto.UUID.cast(text) do
      {:ok, ^text} -> {:ok, text}
      _ -> :error
    end
  end

  def session_id(_text), do: :error

  @doc """
  Opens the file a request for `segments` under the session's folder may
  be given, for reading: `{:ok, file}` or `:error`. `file` holds the open
  handle, its `size` when it was opened and its `name`; read it with
  `read/2` or `pread/3`, and close it with `close/1`. It is open in the
  calling process, and only that process can read it.

  Only a regular file inside the folder is given. A session ID that is not
  one as the server writes it, a path that climbs out with `..`, a path
  that passes through a link, the session's folder included, and a file
  with more than one name are refused: an agent could otherwise publish
  any file the server's user can read by linking to it. The checks are
  made on the open file, by `Joseph.VerifiedFile`, which says how.

  `opts` is for tests: `:before_open` is given the path between the look
  at it and the open.
  """
  def open(session_id, segments, opts \\ [])

  def open(session_id, segments, opts) when is_list(segments) and segments != [] do
    case session_id(session_id) do
      {:ok, id} -> VerifiedFile.open(Paths.get(:files), [id | segments], opts)
      :error -> :error
    end
  end

  def open(_session_id, _segments, _opts), do: :error

  @doc """
  Opens and reads the whole of the file `open/3` would give, at most `max`
  bytes, in a process of its own with a time limit
  (`Joseph.VerifiedFile.read_whole/4`, which gives the answers and takes
  the options), so that a FIFO put in its place cannot hold the caller.
  """
  def read_file(session_id, segments, max, opts \\ []) when is_list(segments) do
    with {:ok, id} <- session_id(session_id),
         true <- segments != [] do
      VerifiedFile.read_whole(Paths.get(:files), [id | segments], max, opts)
    else
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Reads the whole of a file `open/2` gave, when it holds no more than `max`
  bytes: `{:ok, bytes}`, `{:error, :too_large}`, or `{:error, reason}`.

  It reads from the handle, from where it stands, and never more than
  `max + 1` bytes, so a file that grew after it was opened is still
  refused and is never read whole.
  """
  defdelegate read(file, max), to: VerifiedFile

  @doc """
  Reads up to `count` bytes at `offset` of a file `open/2` gave: `{:ok,
  bytes}`, `:eof` or `{:error, reason}`.
  """
  defdelegate pread(file, offset, count), to: VerifiedFile

  @doc "Closes a file `open/2` gave."
  defdelegate close(file), to: VerifiedFile

  @doc "Removes the session's folder and what is in it."
  def remove(session_id) do
    File.rm_rf(Path.join(Paths.get(:files), session_id))
    :ok
  end

  defp encode(path) do
    path
    |> Path.split()
    |> Enum.map_join("/", fn segment -> URI.encode(segment, &URI.char_unreserved?/1) end)
  end
end
