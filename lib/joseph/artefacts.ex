defmodule Joseph.Artefacts do
  @moduledoc """
  The artefact store: what tasks hand over when they finish, kept in the
  vault's `artefacts` folder and indexed in the `artefacts` table.

  A task names its artefacts in `complete_task`. Each one is a path, a
  web address or a few words:

    * A file or directory in the task's workspace, or in its files area
      (given as a path or as its address under `/files/`), is copied to
      `artefacts/<date>/<task>/` in the vault. This happens when the task
      completes, so the copy is there before a scratch area is removed.
    * A web address is recorded as a `link`.
    * Anything else is recorded as a `note`, and nothing is copied. That
      includes a path outside the task's own directories: the vault may be
      synced to other machines, and an agent that has been led astray must
      not be able to put any file the server's user can read into it.

  Links are never followed, in the path itself or inside a directory that
  is copied.
  """

  import Ecto.Query

  alias Joseph.Artefacts.Artefact
  alias Joseph.Files
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Vault
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  @default_limit 100

  @doc """
  Stores the artefacts a session names as it completes. Each is a string,
  or a map with `:path` and optionally `:summary`. Returns the rows, in
  the order given. Entries that are neither, or are empty, are left out.
  """
  def store(%Session{} = session, artefacts, now \\ DateTime.utc_now()) when is_list(artefacts) do
    folder = folder(session, now)
    roots = roots(session)

    artefacts
    |> Enum.map(&entry/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn {path, summary} ->
      {kind, vault_path} = keep(path, roots, folder)

      Repo.insert!(%Artefact{
        session_id: session.id,
        workspace_id: session.workspace_id,
        path: path,
        vault_path: vault_path,
        kind: kind,
        summary: summary
      })
    end)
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
      {String.trim(path), if(is_binary(summary) and summary != "", do: summary)}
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
  # its files area.
  defp roots(session) do
    workspace =
      case Workspaces.get(session.workspace_id) do
        %Workspace{path: path} when is_binary(path) -> path
        _ -> Workspaces.private_dir(session.id)
      end

    %{
      workspace: workspace,
      files: Path.join(Paths.get(:files), session.id),
      files_url: Files.url(session.id) <> "/"
    }
  end

  defp keep(path, roots, folder) do
    case find(path, roots) do
      {:ok, source, relative, type} ->
        case copy(type, source, folder, relative) do
          {:ok, vault_path} -> {Atom.to_string(type), vault_path}
          :error -> {"note", nil}
        end

      :error ->
        if path =~ ~r/\Ahttps?:\/\/\S+\z/, do: {"link", nil}, else: {"note", nil}
    end
  end

  # The file or directory `path` means, if it is one the task may hand
  # over: `{:ok, absolute, relative_to_its_root, :file | :directory}`.
  defp find(path, roots) do
    candidates =
      case path do
        "http" <> _ ->
          if String.starts_with?(path, roots.files_url) do
            relative = path |> String.replace_prefix(roots.files_url, "") |> URI.decode()
            [{roots.files, Path.join(roots.files, relative)}]
          else
            []
          end

        _ ->
          absolute = Path.expand(path, roots.workspace)
          [{roots.workspace, absolute}, {roots.files, absolute}]
      end

    Enum.find_value(candidates, :error, fn {root, absolute} ->
      with [_ | _] = segments <- inside(root, Path.expand(absolute)),
           {:ok, type} <- real(root, segments) do
        {:ok, Path.join([root | segments]), Path.join(segments), type}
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

  defp copy(:file, source, folder, relative) do
    target = free(folder <> "/" <> relative)

    case Vault.copy(:artefacts, target, source) do
      {:ok, _path} -> {:ok, "artefacts/" <> target}
      {:error, _reason} -> :error
    end
  end

  defp copy(:directory, source, folder, relative) do
    target = free(folder <> "/" <> relative)

    copied? =
      Enum.all?(regular_files(source, ""), fn file ->
        match?(
          {:ok, _},
          Vault.copy(:artefacts, target <> "/" <> file, Path.join(source, file))
        )
      end)

    # An empty directory is kept too, as a directory.
    with true <- copied?,
         {:ok, path} <- Vault.resolve(:artefacts, target),
         :ok <- File.mkdir_p(path) do
      {:ok, "artefacts/" <> target}
    else
      _ -> :error
    end
  end

  # A name in the store that nothing has yet: `report.md`, then
  # `report-2.md`. Two artefacts of one task can have the same name when
  # one is in the workspace and one in the files area.
  defp free(target, n \\ 1) do
    candidate =
      if n == 1 do
        target
      else
        Path.rootname(target) <> "-" <> Integer.to_string(n) <> Path.extname(target)
      end

    case Vault.resolve(:artefacts, candidate) do
      {:ok, path} -> if File.exists?(path), do: free(target, n + 1), else: candidate
      {:error, _} -> candidate
    end
  end

  defp regular_files(root, relative) do
    case File.ls(Path.join(root, relative)) do
      {:ok, names} ->
        names
        |> Enum.sort()
        |> Enum.flat_map(fn name ->
          path = if relative == "", do: name, else: relative <> "/" <> name

          case File.lstat(Path.join(root, path)) do
            {:ok, %File.Stat{type: :regular}} -> [path]
            {:ok, %File.Stat{type: :directory}} -> regular_files(root, path)
            _ -> []
          end
        end)

      {:error, _} ->
        []
    end
  end
end
