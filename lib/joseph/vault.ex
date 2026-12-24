defmodule Joseph.Vault do
  @moduledoc """
  The vault: a directory for everything worth keeping, which the user may
  sync or back up with any tool they like.

      vault/
        coordinator/   Joseph's memory (`Joseph.Memory`)
        repos/         what Joseph has learnt about each repository
        workspaces/    named workspaces
        artefacts/     task outputs, by date and task
        schedules/     schedule definitions
        inbox/         dropped files become events
        digests/       daily summaries as markdown
        dictation/     the dictation glossary
        subscriptions/ MQTT subscriptions (`Joseph.Subscriptions`)
        widgets/       the widgets Joseph builds (`Joseph.Widgets`)

  The vault is at `Joseph.Paths.get(:vault)`. A folder can be put somewhere
  else under `config :joseph, :vault_folders`, a keyword list of folder to
  directory.

  Sync tools read these folders while the server writes to them, so every
  write the server makes is atomic: the content goes to a temporary file
  beside the target, which is then renamed over it. Writes to one folder
  happen one at a time.

  Repository worktrees, the database, scratch areas and secrets stay out
  of the vault.
  """

  alias Joseph.Paths
  alias Joseph.VerifiedFile

  require Logger

  @folders ~w(coordinator repos workspaces artefacts schedules inbox digests dictation widgets subscriptions)a

  # A file `write/3` or `commit/2` leaves beside its target while it works:
  # `.<target>.<random>.tmp` or `.old`.
  @leftover ~r/\A\.(.+)\.[A-Za-z0-9_-]{8}\.(tmp|old)\z/

  # How long, in milliseconds, the open of a file to copy may take. It is
  # long, since a copy given up on a busy machine has to be made again.
  @copy_open_timeout 10_000

  # A test makes `commit/2` stop at any of its steps, as a crash would,
  # with a function under this key in the process dictionary: it is
  # called with each step, `{:staged | :kept | :placed | :removed |
  # :finished, path}`, and stops the change by raising or throwing.
  @step {__MODULE__, :step}

  def folders, do: @folders

  @doc "The directory of a vault folder, created if it does not exist."
  def dir(folder) when folder in @folders do
    dir = location(folder)
    File.mkdir_p!(dir)
    dir
  end

  @doc "Creates every folder of the vault."
  def ensure!, do: Enum.each(@folders, &dir/1)

  @doc """
  The absolute path of `relative` in a vault folder: `{:ok, path}`, or
  `{:error, :invalid_path}`.

  `relative` has to stay inside the folder. A path with an empty, `.` or
  `..` part is refused, and so is one that passes through a link, since a
  link could lead anywhere the server's user can write. The folder itself
  counts: if it is a link, nothing in it resolves.
  """
  def resolve(folder, relative) when folder in @folders and is_binary(relative) do
    root = location(folder)
    segments = String.split(relative, "/")

    if Enum.all?(segments, &safe_segment?/1) and no_links?(root, segments) do
      {:ok, Path.join([root | segments])}
    else
      {:error, :invalid_path}
    end
  end

  def resolve(_folder, _relative), do: {:error, :invalid_path}

  @doc """
  Writes `content` to `relative` in a vault folder, atomically. Returns
  `{:ok, path}`, `{:error, :invalid_path}` or `{:error, {:file, path,
  reason}}`.
  """
  def write(folder, relative, content) do
    with {:ok, path} <- resolve(folder, relative) do
      locked(folder, fn -> put(path, &File.write(&1, content, [:exclusive])) end)
    end
  end

  @doc """
  Copies the file at `segments` below `base` to `relative` in a vault
  folder, atomically. Returns as `write/3` does.

  The file is opened by `Joseph.VerifiedFile` once it is this writer's
  turn, and copied from the open handle, so a link put in its place or in
  a folder's while the copy waited is not followed. A file with a second
  name (a hard link) is copied, since build tools make them.
  """
  def copy(folder, relative, base, segments) do
    with {:ok, path} <- resolve(folder, relative) do
      locked(folder, fn -> put(path, &copy_file(base, segments, &1)) end)
    end
  end

  @doc """
  Makes several changes to the files of a vault folder as one: either
  every change is made or, when one fails, none is. `changes` is a list
  of `{relative, content}`, where `content` is the iodata to put in the
  file or `:delete` to remove it; a file to remove that is not there is
  no change. Returns `:ok`, `{:error, :invalid_path}` or `{:error, {:file,
  path, reason}}`.

  Every new file is written beside its target first. Then, in the order
  given, each file to replace is kept under a second name (a hard link,
  so that the file never goes missing while it is replaced), each new one
  is renamed into place and each file to remove is renamed aside. A
  failure on the way puts every file back as it was and removes what was
  written. Only once all are in place are the kept copies removed; one
  that cannot be is left beside its file (`.<name>.<random>.old`), for the
  caller to sweep and count. Put the file that describes the others last,
  as `data.json` is put after a widget's pictures and series, so that a
  crash part way leaves it describing the files as they were.

  Each path is checked for links again under the folder's lock, just
  before the change. Erlang has no `openat` or `renameat`, so a folder on
  the way swapped for a link after that check is not caught; the
  temporary files are created with `O_EXCL`, so none is written through a
  link.
  """
  def commit(folder, changes) when folder in @folders and is_list(changes) do
    locked(folder, fn ->
      with {:ok, resolved} <- resolve_changes(folder, changes),
           {:ok, staged} <- stage(resolved) do
        case swap(staged, []) do
          {:ok, done} ->
            finish(done)

          {:error, reason, done, left} ->
            undo(done)
            for {_path, temporary} <- left, is_binary(temporary), do: File.rm(temporary)
            {:error, reason}
        end
      end
    end)
  end

  # Each change's path, the last change to a path winning.
  defp resolve_changes(folder, changes) do
    changes
    |> Enum.reverse()
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.reverse()
    |> Enum.reduce_while({:ok, []}, fn {relative, content}, {:ok, acc} ->
      case resolve(folder, relative) do
        {:ok, path} -> {:cont, {:ok, [{path, content} | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, resolved} -> {:ok, Enum.reverse(resolved)}
      error -> error
    end
  end

  # Every new file written beside its target, as `{path, temporary}`; a
  # removal stays `{path, :delete}`.
  defp stage(resolved) do
    Enum.reduce_while(resolved, {:ok, []}, fn
      {path, :delete}, {:ok, acc} ->
        {:cont, {:ok, [{path, :delete} | acc]}}

      {path, content}, {:ok, acc} ->
        temporary = beside(path, "tmp")

        with :ok <- File.mkdir_p(Path.dirname(path)),
             :ok <- File.write(temporary, content, [:exclusive]) do
          step(:staged, path)
          {:cont, {:ok, [{path, temporary} | acc]}}
        else
          {:error, reason} ->
            File.rm(temporary)
            for {_path, staged} <- acc, is_binary(staged), do: File.rm(staged)
            {:halt, {:error, {:file, path, reason}}}
        end
    end)
    |> case do
      {:ok, staged} -> {:ok, Enum.reverse(staged)}
      error -> error
    end
  end

  # Puts each change in place, in order. `done` records how to undo each.
  defp swap([], done), do: {:ok, done}

  defp swap([{path, change} | rest] = left, done) do
    case swap_one(path, change) do
      {:ok, nil} -> swap(rest, done)
      {:ok, step} -> swap(rest, [step | done])
      {:error, reason} -> {:error, {:file, path, reason}, done, left}
    end
  end

  defp swap_one(path, :delete) do
    case File.lstat(path) do
      {:error, :enoent} ->
        {:ok, nil}

      {:ok, %File.Stat{type: :directory}} ->
        {:error, :eisdir}

      {:ok, _stat} ->
        old = beside(path, "old")

        with :ok <- File.rename(path, old) do
          step(:removed, path)
          {:ok, {:removed, path, old}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp swap_one(path, temporary) do
    case File.lstat(path) do
      {:error, :enoent} ->
        with :ok <- File.rename(temporary, path) do
          step(:placed, path)
          {:ok, {:created, path}}
        end

      {:ok, %File.Stat{type: :directory}} ->
        {:error, :eisdir}

      {:ok, %File.Stat{type: type}} ->
        old = beside(path, "old")

        # A hard link keeps the file under its name until the rename
        # replaces it; where there are none, it is renamed aside.
        kept =
          with {:error, _} <- if(type == :regular, do: File.ln(path, old), else: {:error, :link}),
               :ok <- File.rename(path, old),
               do: :renamed

        case kept do
          {:error, reason} ->
            {:error, reason}

          how ->
            step(:kept, path)

            case File.rename(temporary, path) do
              :ok ->
                step(:placed, path)
                {:ok, {:replaced, path, old}}

              # Linked, the file is still in place under its name, so only
              # the second name goes; renamed aside, it comes back.
              {:error, reason} ->
                if how == :renamed, do: restore(old, path), else: File.rm(old)
                {:error, reason}
            end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp undo(done) do
    Enum.each(done, fn
      {:created, path} -> unless File.rm(path) == :ok, do: undo_failed(path)
      {:replaced, path, old} -> restore(old, path)
      {:removed, path, old} -> restore(old, path)
    end)
  end

  defp restore(old, path) do
    unless File.rename(old, path) == :ok, do: undo_failed(path)
  end

  defp undo_failed(path),
    do: Logger.error("A vault change could not be undone at #{inspect(path)}")

  # The kept copies go once every change is in place.
  defp finish(done) do
    for {kind, path, old} <- Enum.reverse(done), kind in [:replaced, :removed] do
      case File.rm(old) do
        :ok ->
          step(:finished, path)

        {:error, reason} ->
          Logger.warning(
            "The old copy of #{inspect(path)} could not be removed: #{Joseph.Failure.name(reason)}"
          )
      end
    end

    :ok
  end

  defp step(kind, path) do
    case Process.get(@step) do
      nil -> :ok
      fun -> fun.({kind, path})
    end
  end

  defp beside(path, kind),
    do: Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{random()}.#{kind}")

  @doc """
  Whether `name` is one of the files `write/3` and `commit/2` leave beside
  a target while they work, which a crash or a failed removal can leave
  behind.
  """
  def leftover?(name) when is_binary(name), do: Regex.match?(@leftover, name)

  @doc """
  Whether `name` is the copy `commit/2` keeps of the file `target`, in the
  same folder, while it replaces or removes it.
  """
  def backup_of?(name, target) when is_binary(name) and is_binary(target) do
    case Regex.run(@leftover, name) do
      [_, ^target, "old"] -> true
      _ -> false
    end
  end

  @doc """
  Puts right what a crash part way through `commit/2` or `write/3`, or a
  kept copy that could not be removed, left in the folders `relatives` of
  a vault folder, under the folder's lock. Returns `:ok`.

  The leftovers of each file are taken together. By default a temporary
  file goes, and so do the kept copies of a file that is in place. A kept
  copy whose file is missing may be the only copy, so it is put back,
  which undoes for that file the change that was being made, and any
  other copies go.

  `:choose`, a function, decides instead which copy a file keeps. It is
  given the file's path and its candidates, every regular file among the
  file itself (first, when it is there), its kept copies and its
  temporary files, and returns `{:keep, candidate}`, which puts that one
  in place and removes the others; `:remove`, which removes them all, the
  file itself included, for a file the caller's record says should not be
  there; `:leave`, which changes nothing; or `:default`. A caller with a
  record of what each file should hold, such as `data.json` for a
  widget's pictures and series, uses it so that the copy that matches the
  record is never the one removed.

  What cannot be put right is logged and left.
  """
  def sweep(folder, relatives, opts \\ []) when folder in @folders and is_list(relatives) do
    choose = Keyword.get(opts, :choose, fn _path, _candidates -> :default end)

    locked(folder, fn ->
      for relative <- relatives,
          {:ok, dir} <- [resolve(folder, relative)],
          {:ok, names} <- [File.ls(dir)],
          {target, leftovers} <- leftovers_by_target(dir, names),
          do: sweep_target(Path.join(dir, target), leftovers, choose)

      :ok
    end)
  end

  # The leftovers in `dir` that are regular files, by the file they were
  # left beside, as `{target, [{kind, path}]}`, the kept copies first.
  defp leftovers_by_target(dir, names) do
    names
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      with [_, target, kind] <- Regex.run(@leftover, name),
           path = Path.join(dir, name),
           {:ok, %File.Stat{type: :regular}} <- File.lstat(path) do
        [{target, {kind, path}}]
      else
        _ -> []
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {target, found} -> {target, Enum.sort_by(found, &(elem(&1, 0) != "old"))} end)
  end

  defp sweep_target(path, leftovers, choose) do
    in_place? = match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
    present? = match?({:ok, _}, File.lstat(path))
    paths = Enum.map(leftovers, &elem(&1, 1))
    candidates = if(in_place?, do: [path], else: []) ++ paths

    case choose.(path, candidates) do
      {:keep, ^path} when in_place? ->
        remove_all(paths)

      {:keep, chosen} when in_place? or not present? ->
        if chosen in paths,
          do: put_back(chosen, path, paths -- [chosen]),
          else: sweep_failed(path, {:not_a_candidate, chosen})

      {:keep, _chosen} ->
        sweep_failed(path, :not_a_file)

      :remove when in_place? or not present? ->
        remove_all(candidates)

      :remove ->
        sweep_failed(path, :not_a_file)

      :leave ->
        :ok

      _default ->
        case leftovers do
          _ when present? ->
            remove_all(paths)

          [{"old", old} | _] ->
            put_back(old, path, paths -- [old])

          _only_temporary ->
            remove_all(paths)
        end
    end
  end

  # Puts `chosen` in place of `path` in one rename, then removes the rest.
  defp put_back(chosen, path, rest) do
    case File.rename(chosen, path) do
      :ok -> remove_all(rest)
      error -> sweep_failed(chosen, error)
    end
  end

  defp remove_all(paths) do
    for path <- paths do
      case File.rm(path) do
        :ok -> :ok
        error -> sweep_failed(path, error)
      end
    end
  end

  defp sweep_failed(path, reason),
    do: Logger.warning("Could not put right #{inspect(path)}: #{Joseph.Failure.name(reason)}")

  @doc """
  Runs `fun` as the only writer to a vault folder, and returns what it
  returns.

  Writers take the folder in the order they ask (`Joseph.Vault.Queue`),
  each as soon as the one before is done. `:timeout` limits how long a
  writer waits, in milliseconds (`:infinity` by default): one whose turn
  has not come within it gets `{:error, :busy}` and `fun` is not run.

  A process that already holds the folder's lock runs `fun` at once, so
  that `write/3` can be called inside `locked/3`. Taking the lock again
  would release it when the inner call ended, since `:global` does not
  count how often one requester holds a lock.
  """
  def locked(folder, fun, opts \\ []) when folder in @folders and is_function(fun, 0) do
    if Process.get({__MODULE__, :holding, folder}),
      do: fun.(),
      else: take(folder, fun, Keyword.get(opts, :timeout, :infinity))
  end

  defp take(folder, fun, timeout) do
    deadline =
      if timeout == :infinity, do: :infinity, else: System.monotonic_time(:millisecond) + timeout

    case __MODULE__.Queue.wait(folder, timeout) do
      {:ok, ticket} ->
        try do
          hold(folder, fun, deadline)
        after
          __MODULE__.Queue.done(ticket)
        end

      :unavailable ->
        hold(folder, fun, deadline)

      {:error, :timeout} ->
        {:error, :busy}
    end
  end

  # The lock itself is `:global`'s, which the writer whose turn it is
  # finds free at once. Without a turn (the queue is not running, or
  # was started again and gave out turns it had given before), it is
  # tried every few milliseconds until the deadline.
  defp hold(folder, fun, deadline) do
    lock = {{__MODULE__, folder}, self()}
    held = {__MODULE__, :holding, folder}

    if set_lock(lock, deadline) do
      Process.put(held, true)

      try do
        fun.()
      after
        Process.delete(held)
        :global.del_lock(lock, [node()])
      end
    else
      {:error, :busy}
    end
  end

  defp set_lock(lock, deadline) do
    cond do
      :global.set_lock(lock, [node()], 0) ->
        true

      deadline != :infinity and System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(5)
        set_lock(lock, deadline)
    end
  end

  @doc "Where a vault folder is, whether or not it exists yet."
  def location(folder) when folder in @folders do
    :joseph
    |> Application.get_env(:vault_folders, [])
    |> Keyword.get(folder) ||
      Path.join(Paths.get(:vault), Atom.to_string(folder))
  end

  # Fills a temporary file beside `path` with `fill`, then renames it into
  # place, so that nothing reading the folder sees half a file.
  defp put(path, fill) do
    temporary =
      Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{random()}.tmp")

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- fill.(temporary),
         :ok <- File.rename(temporary, path) do
      {:ok, path}
    else
      {:error, reason} ->
        File.rm(temporary)
        {:error, {:file, path, reason}}
    end
  end

  defp copy_file(base, segments, target) do
    case VerifiedFile.open(base, segments, hard_links: true, open_timeout: @copy_open_timeout) do
      {:ok, file} ->
        try do
          with {:ok, _bytes} <- :file.copy(file.fd, target), do: :ok
        after
          VerifiedFile.close(file)
        end

      :error ->
        {:error, not_opened(Path.join([base | segments]))}
    end
  end

  # `Joseph.VerifiedFile` does not say why it opened nothing.
  defp not_opened(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, access: access}} when access in [:none, :write] -> :eacces
      {:ok, _stat} -> :not_opened
      {:error, reason} -> reason
    end
  end

  defp random, do: 6 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp safe_segment?(segment) do
    segment not in ["", ".", ".."] and not String.contains?(segment, ["\\", <<0>>])
  end

  # Whatever already exists on the way down, from the folder itself to the
  # target, must not be a link.
  defp no_links?(root, segments) do
    [root | Enum.scan(segments, root, &Path.join(&2, &1))]
    |> Enum.all?(fn path ->
      case File.lstat(path) do
        {:ok, %File.Stat{type: :symlink}} -> false
        _ -> true
      end
    end)
  end
end
