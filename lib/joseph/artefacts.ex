defmodule Joseph.Artefacts do
  # How many seconds after a failed copy the next one counts as a try. It
  # is under the half minute between two checks of `Joseph.Tasks.Endings`.
  @tries_apart 20

  @moduledoc """
  The artefact store: what tasks hand over when they finish, kept in the
  vault's `artefacts` folder and indexed in the `artefacts` table.

  A task names its artefacts in `complete_task`. Each one is a path, a
  web address or a few words:

    * A file or directory in the task's workspace, or in its files area
      (given as a path or as its address under `/files/`), is copied to
      `artefacts/<date>/<task>/` in the vault. This happens when the task
      completes, so the copy is there before a scratch area is removed. A
      copy that fails is tried again for a while (`Joseph.Tasks.Endings`),
      and becomes a `note` when it is given up.
    * A web address is recorded as a `link`.
    * Anything else is recorded as a `note`, and nothing is copied. That
      includes a path outside the task's own directories: the vault may be
      synced to other machines, and an agent that has been led astray must
      not be able to put any file the server's user can read into it.

  Links are never followed, in the path itself or inside a directory that
  is copied. Each file is copied from a handle that `Joseph.VerifiedFile`
  has checked, so a link swapped in after the path was looked at is not
  followed either.
  """

  import Ecto.Query

  alias Joseph.Artefacts.Artefact
  alias Joseph.Failure
  alias Joseph.Files
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Vault
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  @default_limit 100

  @doc """
  Copies the artefacts a session names as it completes into the store.
  Each is a string, or a map with `:path` and optionally `:summary`.
  Entries that are neither, or are empty, are left out.

  Returns `{rows, failed}`: the rows for `insert!/1`, in the order given,
  and the files and directories that are the task's to hand over and could
  not be copied, each as a map of `"path"`, `"summary"`, `"tries"`,
  `"tried_at"` (Unix time) and `"reason"` in words that are safe to log.
  Such a map can be given to `copy/3` again, which counts one more try if
  the last one counted was at least #{@tries_apart} seconds ago. It then stays a
  failure when its file has gone, since it was there the first time.

  The copies get the same names each time, so running it again for a task
  and a date writes over what an attempt that was cut short left behind.
  """
  def copy(%Session{} = session, artefacts, now) when is_list(artefacts) do
    folder = folder(session, now)
    roots = roots(session)

    {results, _taken} =
      artefacts
      |> Enum.map(&entry/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.map_reduce(taken(), fn entry, taken ->
        case keep(entry, roots, folder, taken) do
          {:failed, reason} ->
            {tries, tried_at} = count(entry)

            failed = %{
              "path" => entry.path,
              "summary" => entry.summary,
              "tries" => tries,
              "tried_at" => tried_at,
              "reason" => reason
            }

            {{:failed, failed}, taken}

          {kind, vault_path, taken} ->
            {{:row, row(session, entry, kind, vault_path)}, taken}
        end
      end)

    {for({:row, row} <- results, do: row), for({:failed, entry} <- results, do: entry)}
  end

  # A task can repeat `complete_task` as fast as it likes, and each call
  # tries again. Tries that close together would use up the count before
  # whatever is wrong has had time to pass. A clock put back counts too.
  defp count(%{tries: tries, tried_at: last}) do
    now = System.os_time(:second)
    apart = Application.get_env(:joseph, :artefact_tries_apart, @tries_apart)

    if last != nil and abs(now - last) < apart,
      do: {tries, last},
      else: {tries + 1, now}
  end

  @doc """
  The row for an artefact that `copy/3` could not copy and that is given
  up: a `note`, with nothing in the store.
  """
  def given_up(%Session{} = session, failed), do: row(session, entry(failed), "note", nil)

  defp row(session, entry, kind, vault_path) do
    %Artefact{
      session_id: session.id,
      workspace_id: session.workspace_id,
      path: entry.path,
      vault_path: vault_path,
      kind: kind,
      summary: entry.summary
    }
  end

  @doc "Inserts the rows `copy/3` made, inside the caller's transaction."
  def insert!(rows), do: Enum.map(rows, &Repo.insert!/1)

  # The names in the store that a recorded artefact has.
  defp taken do
    from(a in Artefact, where: not is_nil(a.vault_path), select: a.vault_path)
    |> Repo.all()
    |> MapSet.new(&String.replace_prefix(&1, "artefacts/", ""))
  end

  @doc """
  Artefacts, newest first. Options: `:session_id` for one task's, and
  `:limit` (default #{@default_limit}).
  """
  def list(opts \\ []) do
    query =
      from a in Artefact,
        order_by: [desc: a.inserted_at, desc: a.id],
        limit: ^(opts[:limit] || @default_limit)

    query =
      case opts[:session_id] do
        nil -> query
        id -> where(query, [a], a.session_id == ^id)
      end

    Repo.all(query)
  end

  @doc "Where an artefact's copy is on disk, or `nil` when there is none."
  def location(%Artefact{vault_path: nil}), do: nil

  def location(%Artefact{vault_path: "artefacts/" <> relative}),
    do: Path.join(Vault.dir(:artefacts), relative)

  defp entry(path) when is_binary(path), do: entry(%{path: path})

  defp entry(%{} = map) do
    path = map[:path] || map["path"]
    summary = map[:summary] || map["summary"]

    if is_binary(path) and String.trim(path) != "" do
      %{
        path: String.trim(path),
        summary: if(is_binary(summary) and summary != "", do: summary),
        tries: map["tries"] || 0,
        tried_at: map["tried_at"]
      }
    end
  end

  defp entry(_other), do: nil

  # The task's folder in the store: the date it finished, then its name
  # and the start of its ID, which keeps apart two tasks of one name.
  defp folder(session, now) do
    slug =
      (session.name || "")
      |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
      |> String.trim("-")
      |> String.trim_leading(".")
      |> String.slice(0, 60)

    id = String.slice(session.id, 0, 8)
    task = if slug == "", do: id, else: slug <> "-" <> id

    Date.to_iso8601(DateTime.to_date(now)) <> "/" <> task
  end

  # The directories a task may hand files over from: where it works, and
  # its files area. Each is a trusted base and the names below it, which
  # may not be links. The task's own directory is one of those names, as
  # the task could put a link in its place. Only the direct lane's checkout
  # is trusted as it stands, because the user configured its path.
  defp roots(session) do
    workspace =
      case Workspaces.get(session.workspace_id) do
        %Workspace{path: path, lane: "direct"} when is_binary(path) -> {path, []}
        %Workspace{path: path} when is_binary(path) -> below_parent(path)
        _ -> below_parent(Workspaces.private_dir(session.id))
      end

    %{
      workspace: workspace,
      files: {Paths.get(:files), [session.id]},
      files_url: Files.url(session.id) <> "/"
    }
  end

  defp below_parent(path), do: {Path.dirname(path), [Path.basename(path)]}
  defp dir({base, above}), do: Path.join([base | above])

  defp keep(%{path: path, tries: tries}, roots, folder, taken) do
    case find(path, roots) do
      {:ok, {_base, _segments} = source, relative, type} ->
        target = free(folder <> "/" <> relative, taken)

        case try_copy(type, source, target) do
          {:ok, files} ->
            {Atom.to_string(type), "artefacts/" <> target, MapSet.union(taken, files)}

          {:error, reason} ->
            {:failed, reason}
        end

      :error when tries > 0 ->
        {:failed, "the file is no longer there"}

      :error ->
        {if(path =~ ~r/\Ahttps?:\/\/\S+\z/, do: "link", else: "note"), nil, taken}
    end
  end

  # The file or directory `path` means, if it is one the task may hand
  # over: `{:ok, {base, segments}, relative_to_its_root, :file | :directory}`.
  defp find(path, roots) do
    candidates =
      case path do
        "http" <> _ ->
          if String.starts_with?(path, roots.files_url) do
            relative = path |> String.replace_prefix(roots.files_url, "") |> URI.decode()
            [{roots.files, Path.join(dir(roots.files), relative)}]
          else
            []
          end

        _ ->
          absolute = Path.expand(path, dir(roots.workspace))
          [{roots.workspace, absolute}, {roots.files, absolute}]
      end

    Enum.find_value(candidates, :error, fn {{base, above} = root, absolute} ->
      with [_ | _] = segments <- inside(dir(root), Path.expand(absolute)),
           {:ok, type} <- real(base, above ++ segments) do
        {:ok, {base, above ++ segments}, Path.join(segments), type}
      else
        _ -> nil
      end
    end)
  end

  # The parts of `path` below `root`, or `nil` when it is not below it.
  defp inside(root, path) do
    root = Path.split(Path.expand(root))
    path = Path.split(path)

    if List.starts_with?(path, root), do: Enum.drop(path, length(root))
  end

  # Every part on the way down must be a real directory, and the last a
  # real file or directory.
  defp real(root, segments) do
    {last, above} = List.pop_at(segments, -1)

    above
    |> Enum.reduce_while(root, fn segment, dir ->
      next = Path.join(dir, segment)

      case File.lstat(next) do
        {:ok, %File.Stat{type: :directory}} -> {:cont, next}
        _ -> {:halt, nil}
      end
    end)
    |> case do
      nil ->
        :error

      dir ->
        case File.lstat(Path.join(dir, last)) do
          {:ok, %File.Stat{type: :regular}} -> {:ok, :file}
          {:ok, %File.Stat{type: :directory}} -> {:ok, :directory}
          _ -> :error
        end
    end
  end

  # Returns the names it has filled, or why it failed in words that are
  # safe to log. One artefact that fails does not stop the rest.
  defp try_copy(type, source, target) do
    case copy_to(type, source, target) do
      {:ok, files} -> {:ok, files}
      {:error, {:file, _path, reason}} -> {:error, Failure.name(reason)}
      {:error, reason} -> {:error, Failure.name(reason)}
    end
  catch
    kind, reason -> {:error, Failure.describe(kind, reason, __STACKTRACE__)}
  end

  # Takes away what an earlier try left of a directory. No artefact has the
  # name (`free/3`). Without this, a copy made in several tries could hold
  # files the task had removed in between.
  defp clear(target) do
    with {:ok, path} <- Vault.resolve(:artefacts, target) do
      Vault.locked(:artefacts, fn ->
        case File.rm_rf(path) do
          {:ok, _removed} -> :ok
          {:error, reason, path} -> {:error, {:file, path, reason}}
        end
      end)
    end
  end

  defp copy_to(:file, {base, segments}, target) do
    with {:ok, _path} <- Vault.copy(:artefacts, target, base, segments),
         do: {:ok, MapSet.new([target])}
  end

  defp copy_to(:directory, source, target) do
    copied = copy_directory(source, target)
    # Part of a directory is not kept: this may have been the last try.
    if match?({:error, _}, copied), do: clear(target)
    copied
  end

  defp copy_directory(source, target) do
    # An empty directory is kept too, as a directory.
    with {:ok, files} <- regular_files(dir(source), ""),
         :ok <- clear(target),
         :ok <- copy_each(files, source, target),
         {:ok, path} <- Vault.resolve(:artefacts, target),
         :ok <- File.mkdir_p(path) do
      {:ok, MapSet.new([target | Enum.map(files, &(target <> "/" <> &1))])}
    end
  end

  defp copy_each(files, {base, segments}, target) do
    Enum.reduce_while(files, :ok, fn file, :ok ->
      case Vault.copy(:artefacts, target <> "/" <> file, base, segments ++ Path.split(file)) do
        {:ok, _path} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # A name in the store that no other artefact has: `report.md`, then
  # `report-2.md`. Two artefacts of one task can have the same name when
  # one is in the workspace and one in the files area. A file that is
  # there and belongs to no artefact was left by an attempt that was cut
  # short, and is written over. Inside a directory that is an artefact,
  # what is there belongs to it.
  defp free(target, taken, n \\ 1) do
    candidate =
      if n == 1 do
        target
      else
        Path.rootname(target) <> "-" <> Integer.to_string(n) <> Path.extname(target)
      end

    if Enum.any?(taken, &(&1 == candidate or String.starts_with?(&1, candidate <> "/"))) or
         (Enum.any?(taken, &String.starts_with?(candidate, &1 <> "/")) and stored?(candidate)),
       do: free(target, taken, n + 1),
       else: candidate
  end

  defp stored?(name) do
    case Vault.resolve(:artefacts, name) do
      {:ok, path} -> match?({:ok, _stat}, File.lstat(path))
      _ -> false
    end
  end

  # `{:ok, paths}`, or the error of a directory that cannot be read, since
  # a copy without its files would look whole.
  defp regular_files(root, relative) do
    with {:ok, names} <- File.ls(Path.join(root, relative)) do
      names
      |> Enum.sort()
      |> Enum.reduce_while({:ok, []}, fn name, {:ok, found} ->
        path = if relative == "", do: name, else: relative <> "/" <> name

        case below(root, path) do
          {:ok, files} -> {:cont, {:ok, found ++ files}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp below(root, path) do
    case File.lstat(Path.join(root, path)) do
      {:ok, %File.Stat{type: :regular}} -> {:ok, [path]}
      {:ok, %File.Stat{type: :directory}} -> regular_files(root, path)
      _ -> {:ok, []}
    end
  end
end
