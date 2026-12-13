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

  @folders ~w(coordinator repos workspaces artefacts schedules inbox digests dictation widgets)a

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
      locked(folder, fn -> put(path, &File.write(&1, content)) end)
    end
  end

  @doc """
  Copies the file at `source` to `relative` in a vault folder, atomically.
  Returns as `write/3` does.
  """
  def copy(folder, relative, source) do
    with {:ok, path} <- resolve(folder, relative) do
      locked(folder, fn -> put(path, &copy_file(source, &1)) end)
    end
  end

  @doc """
  Runs `fun` as the only writer to a vault folder, and returns what it
  returns.

  A process that already holds the folder's lock runs `fun` at once, so
  that `write/3` can be called inside `locked/2`. Taking the lock again
  would release it when the inner call ended, since `:global` does not
  count how often one requester holds a lock.
  """
  def locked(folder, fun) when folder in @folders and is_function(fun, 0) do
    held = {__MODULE__, :holding, folder}

    if Process.get(held) do
      fun.()
    else
      :global.trans(
        {{__MODULE__, folder}, self()},
        fn ->
          Process.put(held, true)

          try do
            fun.()
          after
            Process.delete(held)
          end
        end,
        [node()]
      )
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

  defp copy_file(source, target) do
    with {:ok, _bytes} <- File.copy(source, target), do: :ok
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
