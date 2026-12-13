defmodule Joseph.VerifiedFile do
  @moduledoc """
  Opens a file below a trusted folder so that what is read is the file
  that was checked, and never more of it than asked for.

  `Joseph.Files` serves a task's files area with it, and `Joseph.Widgets`
  reads the vault's widget files with it, a widget's pictures among them.

  A file is given only when it is a regular file with one name, at
  exactly the place asked for below `base`. A path with `..` or an empty
  name, a path through a link (a folder or the file itself), and a file
  with more than one name (a hard link) are refused: a hard link looks
  like any other file, and on the same file system it can be another
  name for a file anywhere.

  The checks are made on the open file, so nothing can change between
  the check and the read. The path is looked at name by name first
  (`File.lstat/1`), then the file is opened and checked again. On Linux
  the kernel says where the open file is (`/proc/self/fd`), with every
  link resolved, and that has to be `base` and the names asked for
  exactly; a folder or file swapped for a link after the first look is
  caught there. Where there is no `/proc`, the path is looked at again
  after the open and must lead to the file open, which leaves a narrow
  window.

  Opening a FIFO for reading waits for a writer, and Erlang cannot open a
  file without waiting (there is no `O_NONBLOCK`). A FIFO is refused by the
  first look, but one swapped in between the look and the open would hold
  the opening process, and one of the runtime's I/O threads, for ever. So
  every open has a watchdog: when it has not returned after
  `:open_timeout` milliseconds (two seconds), the watchdog opens the
  path's write end without waiting (GNU `dd` with `oflag=nonblock`, which
  creates and truncates nothing), which lets the open return, and the
  check that follows refuses what it opened. `read_whole/4` goes further
  and opens and reads in a process of its own with a time limit, so its
  caller, which may hold a lock, waits no longer than that whatever the
  file does.
  """

  require Logger

  @open_timeout 2_000
  @read_timeout 5_000
  @chunk 64 * 1024

  @doc """
  Opens the file at `segments` below `base` for reading: `{:ok, file}` or
  `:error`. `file` holds the open handle, its `size` when it was opened and
  its `name`; read it with `read/2` or `pread/3` and close it with
  `close/1`. It is open in the calling process, and only that process can
  read it.

  `opts` is for tests: `:open` replaces `:file.open/2`, and
  `:open_timeout` the watchdog's two seconds.
  """
  def open(base, segments, opts \\ [])

  def open(base, segments, opts) when is_binary(base) and is_list(segments) and segments != [] do
    opener = Keyword.get(opts, :open, &:file.open/2)
    path = Path.join([base | segments])

    with true <- Enum.all?(segments, &safe_segment?/1),
         {:ok, before} <- walk(base, segments),
         {:ok, fd} <- watched(path, opts, fn -> opener.(path, [:read, :raw, :binary]) end) do
      case verify(fd, base, segments, before) do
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

  def open(_base, _segments, _opts), do: :error

  @doc """
  Reads the whole of a file `open/3` gave, when it holds no more than `max`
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

  defp read_up_to(_fd, 0, read), do: {:ok, read |> Enum.reverse() |> IO.iodata_to_binary()}

  defp read_up_to(fd, left, read) do
    case :file.read(fd, min(left, @chunk)) do
      {:ok, bytes} -> read_up_to(fd, left - byte_size(bytes), [bytes | read])
      :eof -> read_up_to(fd, 0, read)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Reads up to `count` bytes at `offset` of a file `open/3` gave: `{:ok,
  bytes}`, `:eof` or `{:error, reason}`.
  """
  def pread(%{fd: fd}, offset, count), do: :file.pread(fd, offset, count)

  @doc "Closes a file `open/3` gave."
  def close(%{fd: fd}) do
    :file.close(fd)
    :ok
  end

  @doc """
  Opens the file at `segments` below `base` as `open/3` does and reads the
  whole of it, at most `max` bytes, in a process of its own, waiting at
  most `:timeout` milliseconds (five seconds) for the lot. Returns `{:ok,
  bytes}`, `{:error, {:too_large, size}}` (`size` is `nil` for a file that
  grew past `max` after it was opened), `{:error, :not_found}` when the
  file is refused or missing, `{:error, :timeout}` or `{:error, reason}`.

  The caller never waits longer than the limit, so it may hold a lock.
  `opts` also takes `open/3`'s.
  """
  def read_whole(base, segments, max, opts \\ []) when is_integer(max) and max >= 0 do
    timeout = Keyword.get(opts, :timeout, @read_timeout)
    caller = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn -> send(caller, {ref, open_and_read(base, segments, max, opts)}) end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, {:crashed, reason}}
    after
      max(timeout, 0) ->
        Process.exit(pid, :kill)
        Process.demonitor(monitor, [:flush])

        receive do
          {^ref, _late} -> :ok
        after
          0 -> :ok
        end

        {:error, :timeout}
    end
  end

  defp open_and_read(base, segments, max, opts) do
    case open(base, segments, opts) do
      {:ok, %{size: size} = file} when size > max ->
        close(file)
        {:error, {:too_large, size}}

      {:ok, file} ->
        try do
          case read(file, max) do
            {:ok, bytes} -> {:ok, bytes}
            {:error, :too_large} -> {:error, {:too_large, nil}}
            {:error, reason} -> {:error, reason}
          end
        after
          close(file)
        end

      :error ->
        {:error, :not_found}
    end
  end

  # The open, with a watchdog that lets a FIFO's open return. The
  # watchdog is not linked, so it still runs when the caller is killed
  # while the open waits.
  defp watched(path, opts, open) do
    timeout = Keyword.get(opts, :open_timeout, @open_timeout)

    watchdog =
      spawn(fn ->
        receive do
          :opened -> :ok
        after
          timeout -> unblock(path)
        end
      end)

    try do
      open.()
    after
      send(watchdog, :opened)
    end
  end

  # Opens the write end of whatever is at `path` without waiting, which
  # lets an open of a FIFO for reading return. On a regular file it writes
  # nothing, truncates nothing and creates nothing.
  defp unblock(path) do
    Logger.warning("An open of #{inspect(path)} has not returned; it may be a FIFO")

    Joseph.Command.run(
      "dd",
      [
        "if=/dev/null",
        "of=" <> path,
        "oflag=nonblock,nofollow",
        "conv=notrunc,nocreat",
        "count=0",
        "status=none"
      ],
      timeout: 2_000,
      stderr_to_stdout: true
    )
  rescue
    error ->
      Logger.warning("Could not let the open of #{inspect(path)} return: #{inspect(error)}")
  end

  defp safe_segment?(segment) do
    is_binary(segment) and segment not in ["", ".", ".."] and
      not String.contains?(segment, ["/", "\\", <<0>>])
  end

  # The file at `segments` below `base`, looked at name by name: every
  # folder on the way down has to be a real folder, and the last name a
  # regular file with no other name. `base` itself may be a link, as a
  # configured location can be. Gives `{:ok, stat}` of the file.
  defp walk(base, segments) do
    {folders, [name]} = Enum.split(segments, -1)

    with {:ok, %File.Stat{type: :directory}} <- File.stat(base),
         {:ok, dir} <- folders(base, folders),
         {:ok, %File.Stat{type: :regular, links: 1} = stat} <-
           File.lstat(Path.join(dir, name)) do
      {:ok, stat}
    else
      _ -> :error
    end
  end

  defp folders(base, folders) do
    Enum.reduce_while(folders, {:ok, base}, fn segment, {:ok, dir} ->
      next = Path.join(dir, segment)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :directory}} -> {:cont, {:ok, next}}
        _ -> {:halt, :error}
      end
    end)
  end

  # The open file has to be a regular file with one name, at exactly the
  # place asked for.
  defp verify(fd, base, segments, before) do
    with {:ok, info} <- :file.read_file_info(fd, time: :posix),
         %File.Stat{type: :regular, links: 1} = stat <- File.Stat.from_record(info),
         true <- in_place?(opened_at(fd), stat, base, segments, before) do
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
  # the names asked for, and what comes before them has to be `base`
  # itself.
  defp in_place?({:ok, opened}, _stat, base, segments, _before) do
    suffix = "/" <> Enum.join(segments, "/")

    with true <- String.ends_with?(opened, suffix),
         top = binary_part(opened, 0, byte_size(opened) - byte_size(suffix)),
         {:ok, top} <- File.stat(top),
         {:ok, base} <- File.stat(base) do
      same_file?(top, base)
    else
      _ -> false
    end
  end

  # With no `/proc`, the path is looked at again, and it has to lead to the
  # file open, as it did before the open.
  defp in_place?(:unknown, stat, base, segments, before) do
    case walk(base, segments) do
      {:ok, again} -> same_file?(before, stat) and same_file?(again, stat)
      :error -> false
    end
  end

  defp in_place?(:error, _stat, _base, _segments, _before), do: false

  defp same_file?(%File.Stat{} = a, %File.Stat{} = b),
    do: a.major_device == b.major_device and a.inode == b.inode
end
