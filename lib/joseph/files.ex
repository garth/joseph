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
  any file the server's user can read by linking to it. A hard link looks
  like any other file, and on the same file system it can be another name
  for a file anywhere, so a file has to have one name only.

  The checks are made on the open file, so nothing can change between the
  check and the read: whatever is read comes from the handle checked. The
  path is looked at name by name first (`File.lstat/1`), and the file is
  then opened and checked again. On Linux the kernel says where the open
  file is (`/proc/self/fd`), with every link resolved, and that has to be
  the session's folder and `segments` exactly; a folder swapped for a link
  after the first look, or a file swapped for one, is caught there. Where
  there is no `/proc`, the path is looked at again after the open and the
  file found must be the one open, which leaves a narrow window.

  `opts` is for tests: `:open` replaces `:file.open/2`.
  """
  def open(session_id, segments, opts \\ [])

  def open(session_id, segments, opts) when is_list(segments) and segments != [] do
    opener = Keyword.get(opts, :open, &:file.open/2)

    with {:ok, id} <- session_id(session_id),
         true <- Enum.all?(segments, &safe_segment?/1),
         root = Path.join(Paths.get(:files), id),
         {:ok, before} <- walk(root, segments),
         {:ok, fd} <- opener.(Path.join([root | segments]), [:read, :raw, :binary]) do
      case verify(fd, root, id, segments, before) do
        {:ok, stat} ->
          {:ok, %{fd: fd, size: stat.size, name: List.last(segments)}}

        :error ->
          :file.close(fd)
          :error
      end
    else
      _ -> :error
    end
  end

  def open(_session_id, _segments, _opts), do: :error

  @doc """
  Reads the whole of a file `open/2` gave, when it holds no more than `max`
  bytes: `{:ok, bytes}`, `{:error, :too_large}`, or `{:error, reason}`.

  It reads from the handle, from where it stands, and never more than
  `max + 1` bytes, so a file that grew after it was opened is still
  refused and is never read whole.
  """
  def read(%{fd: fd}, max) when is_integer(max) and max >= 0 do
    case read_up_to(fd, max + 1, []) do
      {:ok, bytes} when byte_size(bytes) > max -> {:error, :too_large}
      result -> result
    end
  end

  @chunk 64 * 1024

  defp read_up_to(_fd, 0, read), do: {:ok, read |> Enum.reverse() |> IO.iodata_to_binary()}

  defp read_up_to(fd, left, read) do
    case :file.read(fd, min(left, @chunk)) do
      {:ok, bytes} -> read_up_to(fd, left - byte_size(bytes), [bytes | read])
      :eof -> read_up_to(fd, 0, read)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Reads up to `count` bytes at `offset` of a file `open/2` gave: `{:ok,
  bytes}`, `:eof` or `{:error, reason}`.
  """
  def pread(%{fd: fd}, offset, count), do: :file.pread(fd, offset, count)

  @doc "Closes a file `open/2` gave."
  def close(%{fd: fd}) do
    :file.close(fd)
    :ok
  end

  defp safe_segment?(segment) do
    is_binary(segment) and segment not in ["", ".", ".."] and
      not String.contains?(segment, ["/", "\\", <<0>>])
  end

  # The file at `segments` under `root`, looked at name by name: `root`
  # itself and every folder on the way down have to be real folders, and
  # the last name a regular file with no other name. Gives `{:ok, stat}`
  # of the file.
  defp walk(root, segments) do
    {folders, [name]} = Enum.split(segments, -1)

    with {:ok, %File.Stat{type: :directory}} <- File.lstat(root),
         {:ok, dir} <- folders(root, folders),
         {:ok, %File.Stat{type: :regular, links: 1} = stat} <-
           File.lstat(Path.join(dir, name)) do
      {:ok, stat}
    else
      _ -> :error
    end
  end

  defp folders(root, folders) do
    Enum.reduce_while(folders, {:ok, root}, fn segment, {:ok, dir} ->
      next = Path.join(dir, segment)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :directory}} -> {:cont, {:ok, next}}
        _ -> {:halt, :error}
      end
    end)
  end

  # The open file has to be a regular file with one name, at exactly the
  # place asked for.
  defp verify(fd, root, id, segments, before) do
    with {:ok, info} <- :file.read_file_info(fd, time: :posix),
         %File.Stat{type: :regular, links: 1} = stat <- File.Stat.from_record(info),
         true <- in_place?(opened_at(fd), stat, root, id, segments, before) do
      {:ok, stat}
    else
      _ -> :error
    end
  end

  # Where the kernel says an open file is, `:unknown` on a system with no
  # `/proc/self/fd`, or `:error`.
  defp opened_at(fd) do
    if proc_fd?() do
      with <<number::native-unsigned-size(32)>> <- :prim_file.get_handle(fd),
           {:ok, target} <- :file.read_link_all(~c"/proc/self/fd/" ++ Integer.to_charlist(number)) do
        {:ok, IO.chardata_to_string(target)}
      else
        _ -> :error
      end
    else
      :unknown
    end
  rescue
    _error -> :error
  end

  defp proc_fd? do
    case :persistent_term.get({__MODULE__, :proc_fd}, nil) do
      nil ->
        found = File.dir?("/proc/self/fd")
        :persistent_term.put({__MODULE__, :proc_fd}, found)
        found

      found ->
        found
    end
  end

  # The kernel's answer has no links and no `..` in it. It has to end with
  # the session's folder and the names asked for, and what comes before
  # them has to be the files location itself.
  defp in_place?({:ok, opened}, _stat, _root, id, segments, _before) do
    suffix = "/" <> Enum.join([id | segments], "/")

    with true <- String.ends_with?(opened, suffix),
         top = binary_part(opened, 0, byte_size(opened) - byte_size(suffix)),
         {:ok, top} <- File.stat(top),
         {:ok, files} <- File.stat(Paths.get(:files)) do
      same_file?(top, files)
    else
      _ -> false
    end
  end

  # With no `/proc`, the path is looked at again, and it has to lead to the
  # file open, as it did before the open.
  defp in_place?(:unknown, stat, root, _id, segments, before) do
    case walk(root, segments) do
      {:ok, again} -> same_file?(before, stat) and same_file?(again, stat)
      :error -> false
    end
  end

  defp in_place?(:error, _stat, _root, _id, _segments, _before), do: false

  defp same_file?(%File.Stat{} = a, %File.Stat{} = b),
    do: a.major_device == b.major_device and a.inode == b.inode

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
