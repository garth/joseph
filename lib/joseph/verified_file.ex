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
  name for a file anywhere. With `backup: true` (the vault's files), a
  second name that is the copy `Joseph.Vault.commit/2` keeps beside the
  file while it replaces it (`Joseph.Vault.backup_of?/2`) is not a
  second name, so a reader that comes in that moment is not refused.

  The checks are made on the open file, so nothing can change between
  the check and the read. The path is looked at name by name first
  (`File.lstat/1`), then the file is opened and checked again. On Linux
  the kernel says where the open file is (`/proc/self/fd`), with every
  link resolved, and that has to be `base` and the names asked for
  exactly; a folder or file swapped for a link after the first look is
  caught there. Where there is no `/proc`, the path is looked at again
  after the open and must lead to the file open, which leaves a narrow
  window.

  Opening a FIFO for reading waits for a writer, Erlang cannot open a
  file without waiting (there is no `O_NONBLOCK`), and a wait in the
  open holds one of the runtime's few I/O threads for as long as it
  lasts: enough of them, and no file or database is read at all. A FIFO
  is refused by the first look, but one swapped in between the look and
  the open, or renamed away once the open waits, would hold that thread
  for ever. So on Linux the runtime never opens the path itself. A
  helper process (`sh` under GNU `timeout`, one of those
  `Joseph.VerifiedFile.Opener` keeps running) opens it and keeps it
  open, and the runtime looks at what the helper holds through
  `/proc/<helper>/fd/3`: only when that is a regular file does the
  runtime open it there, which gives the very file the helper opened,
  never another found by its name, and a regular file opens without
  waiting. A helper whose open waits (a FIFO) is given up after
  `:open_timeout` milliseconds (one second) and killed, so it holds no
  thread of the runtime's and does not stay. Nothing is opened for
  writing, so nothing outside the folder can be written or told of a
  write. Where there is no `/proc`, the runtime opens the path itself,
  and a FIFO swapped in at the right moment can hold the open; the
  server runs on Linux.

  `read_whole/4` opens and reads in a process of its own with a time
  limit, so its caller, which may hold a lock, waits no longer than that
  whatever the file does.
  """

  require Logger

  # The tests allow more, for a busy machine (config/test.exs).
  @open_timeout Application.compile_env(:joseph, [__MODULE__, :open_timeout], 1_000)
  @read_timeout 5_000
  @chunk 64 * 1024
  # How long a helper may live after it is started, beyond the time the
  # runtime waits for it to open the file: long enough for the runtime to
  # open what it holds, after which it has nothing to do.
  @helper_grace 2_000

  # The helper: it opens the file on descriptor 3, says its process ID and
  # waits until its input closes. The path is an argument, never part of
  # the script.
  @helper_script ~S(exec 2>/dev/null 3<"$1" || exit 1; echo "$$"; read -r _)

  @doc """
  Opens the file at `segments` below `base` for reading: `{:ok, file}` or
  `:error`. `file` holds the open handle, its `size` when it was opened and
  its `name`; read it with `read/2` or `pread/3` and close it with
  `close/1`. It is open in the calling process, and only that process can
  read it.

  `opts`: `:backup` (see the moduledoc), `:hard_links`, `true` to open a
  file with more than one name too, `:open_timeout` (the helper's
  second), and for tests `:before_open`, a function given the path, run
  after the path is looked at and before it is opened.
  """
  def open(base, segments, opts \\ [])

  def open(base, segments, opts) when is_binary(base) and is_list(segments) and segments != [] do
    path = Path.join([base | segments])

    with true <- Enum.all?(segments, &safe_segment?/1),
         {:ok, before} <- walk(base, segments, opts),
         _ <- before_open(path, opts),
         {:ok, fd} <- open_file(path, opts) do
      case verify(fd, base, segments, before, opts) do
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
  `opts` also takes `open/3`'s; the helper's wait is never longer than
  the limit.
  """
  def read_whole(base, segments, max, opts \\ []) when is_integer(max) and max >= 0 do
    timeout = Keyword.get(opts, :timeout, @read_timeout)

    opts =
      Keyword.put(
        opts,
        :open_timeout,
        min(Keyword.get(opts, :open_timeout, @open_timeout), timeout)
      )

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

  @doc """
  Whether the regular file at `path`, whose `File.lstat/1` is `stat`, has
  one name. With `backup: true`, a second name in the same folder that is
  `Joseph.Vault`'s kept copy of it does not count.
  """
  def one_name?(path, %File.Stat{} = stat, opts \\ []) do
    case stat.links do
      1 -> true
      2 -> opts[:backup] == true and backup_beside?(path, stat)
      _ -> false
    end
  end

  defp names_allowed?(path, stat, opts),
    do: opts[:hard_links] == true or one_name?(path, stat, opts)

  defp backup_beside?(path, stat) do
    dir = Path.dirname(path)
    name = Path.basename(path)

    case File.ls(dir) do
      {:ok, names} ->
        Enum.any?(names, fn other ->
          Joseph.Vault.backup_of?(other, name) and
            case File.lstat(Path.join(dir, other)) do
              {:ok, %File.Stat{type: :regular} = copy} -> same_file?(copy, stat)
              _ -> false
            end
        end)

      {:error, _} ->
        false
    end
  end

  defp before_open(path, opts) do
    case opts[:before_open] do
      nil -> :ok
      fun when is_function(fun, 1) -> fun.(path)
    end
  end

  # The open, never of the path itself on Linux (see the moduledoc).
  defp open_file(path, opts) do
    if proc_fd?() do
      open_held(path, Keyword.get(opts, :open_timeout, @open_timeout))
    else
      :file.open(path, [:read, :raw, :binary])
    end
  end

  # Has a helper open `path`, waits up to `timeout` for it to say it has,
  # and opens what it holds only when that is a regular file. The helpers
  # are kept running by `Joseph.VerifiedFile.Opener`; when it cannot take
  # the open, a helper is started for this open alone.
  defp open_held(path, timeout) do
    case __MODULE__.Opener.hold(path, timeout) do
      {:ok, ref, os_pid} ->
        try do
          open_descriptor(os_pid)
        after
          __MODULE__.Opener.release(ref)
        end

      :error ->
        :error

      :unavailable ->
        open_once(path, timeout)
    end
  end

  # A helper for one open, held by a process of its own, which lets it go
  # once the file is open here, when this process ends, or when it is
  # given up, so that no message about it is left in the caller's mailbox.
  defp open_once(path, timeout) do
    reply = Process.alias([:reply])
    caller = self()
    holder = spawn(fn -> hold(caller, reply, path, timeout) end)

    receive do
      {^reply, {:ready, os_pid}} ->
        result = open_descriptor(os_pid)
        send(holder, {reply, :done})
        result

      {^reply, :failed} ->
        :error
    after
      max(timeout, 0) ->
        Process.unalias(reply)
        send(holder, {reply, :done})

        receive do
          {^reply, _late} -> :ok
        after
          0 -> :ok
        end

        :error
    end
  end

  # What the helper holds open, opened here through the kernel's link to
  # it, which leads to that very file whatever its name is now. A regular
  # file opens without waiting; anything else is refused unopened.
  defp open_descriptor(os_pid) do
    held = "/proc/#{os_pid}/fd/3"

    with {:ok, %File.Stat{type: :regular}} <- File.stat(held),
         {:ok, fd} <- :file.open(held, [:read, :raw, :binary]) do
      {:ok, fd}
    else
      _ -> :error
    end
  end

  defp hold(caller, reply, path, timeout) do
    monitor = Process.monitor(caller)

    case start_helper(path, timeout) do
      {:ok, port, killer} ->
        case await_helper(port, monitor, "", timeout) do
          {:ok, os_pid} ->
            send(reply, {reply, {:ready, os_pid}})

            # Until the caller has opened what the helper holds, ends, or
            # the helper's own time is up.
            receive do
              {^reply, :done} -> :ok
              {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
            after
              timeout + @helper_grace -> :ok
            end

          :error ->
            send(reply, {reply, :failed})
        end

        stop_helper(port, killer)

      :error ->
        send(reply, {reply, :failed})
    end
  end

  # The helper runs under GNU `timeout`, which kills it once its time is
  # up even if the server stops meanwhile. Without `timeout` it runs
  # alone, and this process kills it when it is let go.
  defp start_helper(path, timeout) do
    sh = System.find_executable("sh") || if(File.exists?("/bin/sh"), do: "/bin/sh")
    guard = System.find_executable("timeout")
    seconds = :erlang.float_to_binary((timeout + @helper_grace) / 1000, decimals: 3)
    helper = [sh, "-c", @helper_script, "sh", path]

    {program, args, killer} =
      if guard,
        do: {guard, ["-s", "KILL", seconds | helper], :guarded},
        else: {sh, tl(helper), :unguarded}

    if sh do
      port =
        Port.open({:spawn_executable, program}, [
          :binary,
          :exit_status,
          :use_stdio,
          args: args,
          env: Joseph.ServerEnv.port()
        ])

      {:ok, port, killer}
    else
      Logger.warning("No sh to open files with; nothing is read")
      :error
    end
  rescue
    error ->
      Logger.warning(
        "Could not start a helper to open a file: " <>
          Joseph.Failure.describe(:error, error, __STACKTRACE__)
      )

      :error
  end

  defp await_helper(port, monitor, seen, timeout) do
    receive do
      {^port, {:data, data}} ->
        seen = seen <> data

        case String.split(seen, "\n", parts: 2) do
          [line, _rest] ->
            case Integer.parse(line) do
              {os_pid, ""} when os_pid > 1 -> {:ok, os_pid}
              _ -> :error
            end

          [_partial] when byte_size(seen) < 32 ->
            await_helper(port, monitor, seen, timeout)

          _ ->
            :error
        end

      {^port, {:exit_status, _status}} ->
        :error

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        :error
    after
      timeout -> :error
    end
  end

  # Under `timeout` the helper ends of itself; without it, it is killed,
  # unless it has exited already (`Joseph.VerifiedFile.Opener.kill/1`).
  defp stop_helper(port, killer) do
    case {killer, Port.info(port, :os_pid)} do
      {:unguarded, {:os_pid, os_pid}} -> __MODULE__.Opener.kill(%{port: port, os_pid: os_pid})
      _ -> Port.close(port)
    end
  rescue
    _error -> :ok
  end

  defp safe_segment?(segment) do
    is_binary(segment) and segment not in ["", ".", ".."] and
      not String.contains?(segment, ["/", "\\", <<0>>])
  end

  # The file at `segments` below `base`, looked at name by name: every
  # folder on the way down has to be a real folder, and the last name a
  # regular file with no other name. `base` itself may be a link, as a
  # configured location can be. Gives `{:ok, stat}` of the file.
  defp walk(base, segments, opts) do
    {folders, [name]} = Enum.split(segments, -1)

    with {:ok, %File.Stat{type: :directory}} <- File.stat(base),
         {:ok, dir} <- folders(base, folders),
         path = Path.join(dir, name),
         {:ok, %File.Stat{type: :regular} = stat} <- File.lstat(path),
         true <- names_allowed?(path, stat, opts) do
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
  defp verify(fd, base, segments, before, opts) do
    path = Path.join([base | segments])

    with {:ok, info} <- :file.read_file_info(fd, time: :posix),
         %File.Stat{type: :regular} = stat <- File.Stat.from_record(info),
         true <- names_allowed?(path, stat, opts),
         true <- in_place?(opened_at(fd), stat, base, segments, before, opts) do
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
  defp in_place?({:ok, opened}, _stat, base, segments, _before, _opts) do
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
  defp in_place?(:unknown, stat, base, segments, before, opts) do
    case walk(base, segments, opts) do
      {:ok, again} -> same_file?(before, stat) and same_file?(again, stat)
      :error -> false
    end
  end

  defp in_place?(:error, _stat, _base, _segments, _before, _opts), do: false

  defp same_file?(%File.Stat{} = a, %File.Stat{} = b),
    do: a.major_device == b.major_device and a.inode == b.inode
end
