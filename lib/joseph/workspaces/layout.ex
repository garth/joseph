defmodule Joseph.Workspaces.Layout do
  @moduledoc """
  The one-off move of task worktrees into the layout they are made in
  now. A task worktree used to be made at `<workspaces>/<repo>/<name>`
  and is now made at `<workspaces>/<repo>/worktrees/<name>`
  (`Joseph.Workspaces.worktrees_dir/1`). Rows keep working from the path
  they store, so nothing moves when the server starts: a person runs this
  after a deploy, with the server stopped.

  It cannot be sent to the installed server, which is not a node
  (`RELEASE_DISTRIBUTION=none`), so `joseph rpc` has nothing to reach. And
  the lock it takes on each workspace is held in the virtual machine that
  runs it, so it must not run in a second copy of the release while the
  server is up. `joseph-release eval` with the service's environment and
  the service stopped is the way. The expression has to start
  `Joseph.Repo` and, for the notes `relocate/0` writes in the sessions'
  logs, `Joseph.PubSub`, `Joseph.Sessions.Registry`,
  `Joseph.Sessions.TaskSupervisor`, `Joseph.Sessions.CrashBudget` (with
  its table) and `Joseph.Sessions.Supervisor`, and nothing else of the
  application: never `Joseph.Sessions.Resumer`. `pending/0` needs the
  repo alone and changes nothing, so it may run beside the server. See
  the note of 14 December 2026 in `docs/upgrading.md`,
  and `scripts/relocate-workspaces.sh` in the host's configuration
  repository, which does all of this.

  `relocate/0` looks at each `repo` row on the branch lane that is not
  removed and whose path's parent is exactly `<workspaces>/<repo>`. Under
  the workspace's lock (`Joseph.Workspaces.lock/2`), with the row read
  again, it skips one, with the reason:

    * `:in_use` while any session that uses it is not closed, which is
      stricter than `Joseph.Workspaces.active_session/1`: a task whose
      worktree was relabelled with another branch is still at work there,
      though it no longer counts as the workspace's; a later run moves it
    * `:missing` when its directory is gone, which the workspaces' own
      checks put right
    * `:target_exists` when `worktrees/<name>` is already there
    * `{:git, output}` when `git worktree move` refuses, as it does a
      locked worktree or one with submodules

  and otherwise runs `git worktree move` in the listed checkout, updates
  the row's path and writes `workspace_moved` to the logs of the sessions
  that used it.

  It is safe to run again, and after a crash: a row whose directory is
  gone while `worktrees/<name>` is there and on git's list for the
  repository was moved without the row being updated, and is put right
  and counted as moved (`recovered: true`).

  It also points each direct-lane row that still stores Joseph's old
  clone at the listed checkout (`Joseph.Workspaces.repoint_direct/2`), when
  no session is at work there and the old clone has nothing that exists
  nowhere else; the old clone's folder is left for a person to delete.

  The `from` and `to` of each move are in the answer, because whoever
  runs it renames the harnesses' own folders for those paths afterwards.
  """

  import Ecto.Query

  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces
  alias Joseph.Workspaces.{Git, Workspace}

  @type result :: %{moved: [map()], skipped: [map()], direct: [map()]}

  @doc "What `relocate/0` would do, with nothing changed."
  @spec pending() :: result()
  def pending, do: run(true)

  @doc "Moves the worktrees and points the direct-lane rows. See the moduledoc."
  @spec relocate() :: result()
  def relocate, do: run(false)

  defp run(dry_run?) do
    worktrees = Enum.map(flat_worktrees(), &move(&1, dry_run?))
    direct = Enum.map(old_direct_rows(), &repoint(&1, dry_run?))

    %{
      moved: for({:moved, entry} <- worktrees, do: entry),
      skipped:
        for({:skipped, entry} <- worktrees, do: entry) ++
          for({:skipped, entry} <- direct, do: entry),
      direct: for({:moved, entry} <- direct, do: entry)
    }
  end

  # The task worktrees in the old layout, oldest first.
  defp flat_worktrees do
    Repo.all(
      from w in Workspace,
        where: w.type == "repo" and is_nil(w.removed_at),
        where: is_nil(w.lane) or w.lane != "direct",
        order_by: [w.inserted_at, w.id]
    )
    |> Enum.filter(&flat?/1)
  end

  defp flat?(%Workspace{repo: repo, path: path}) when is_binary(repo) and is_binary(path),
    do: Path.dirname(Path.expand(path)) == repo_dir(repo)

  defp flat?(_workspace), do: false

  defp repo_dir(repo), do: Path.expand(Path.join(Paths.get(:workspaces), repo))

  defp target(%Workspace{repo: repo, path: path}),
    do: Path.join(Workspaces.worktrees_dir(repo), Path.basename(path))

  defp move(%Workspace{} = workspace, dry_run?) do
    result =
      Workspaces.lock(workspace, fn ->
        case Workspaces.get(workspace.id) do
          %Workspace{removed_at: nil} = current ->
            if flat?(current), do: move_locked(current, dry_run?), else: :gone

          _removed ->
            :gone
        end
      end)

    # Logs are written once the lock has gone.
    case result do
      {:moved, from, moved, entry} ->
        Workspaces.note_moved(moved, from, "layout")
        {:moved, entry}

      {:would_move, entry} ->
        {:moved, entry}

      :gone ->
        {:skipped, skipped(workspace, :changed)}

      {:skipped, _entry} = skipped ->
        skipped
    end
  end

  defp move_locked(%Workspace{path: from} = workspace, dry_run?) do
    to = target(workspace)
    source = Workspaces.repo_path(workspace.repo)

    cond do
      source == nil or not Git.repository?(source) ->
        {:skipped, skipped(workspace, :no_repository)}

      not File.dir?(from) ->
        if File.dir?(to) and registered?(source, to),
          do: record(workspace, from, to, dry_run?, true),
          else: {:skipped, skipped(workspace, :missing)}

      in_use?(workspace) ->
        {:skipped, skipped(workspace, :in_use)}

      match?({:ok, _}, File.lstat(to)) ->
        {:skipped, skipped(workspace, :target_exists)}

      dry_run? ->
        {:would_move, entry(workspace, from, to, false)}

      true ->
        with :ok <- make_dir(Path.dirname(to)),
             :ok <- Git.move_worktree(source, from, to) do
          record(workspace, from, to, false, false)
        else
          {:error, reason} -> {:skipped, skipped(workspace, reason)}
        end
    end
  end

  # The row is updated once the worktree is where it says.
  defp record(workspace, from, to, true = _dry_run?, recovered?),
    do: {:would_move, entry(%{workspace | path: to}, from, to, recovered?)}

  defp record(workspace, from, to, false, recovered?) do
    moved = workspace |> Ecto.Changeset.change(path: to) |> Repo.update!()
    {:moved, from, moved, entry(moved, from, to, recovered?)}
  end

  defp in_use?(%Workspace{id: id}) do
    closed = Session.closed_statuses()
    Repo.exists?(from s in Session, where: s.workspace_id == ^id and s.status not in ^closed)
  end

  # Whether git's list for the repository has a live worktree at `path`.
  defp registered?(source, path) do
    path = Joseph.Workspaces.Git.Dirs.real(path)

    case Git.worktrees(source) do
      {:ok, worktrees} -> Enum.any?(worktrees, &(&1.path == path and not &1.prunable))
      {:error, _} -> false
    end
  end

  defp entry(workspace, from, to, recovered?) do
    entry = %{id: workspace.id, repo: workspace.repo, from: from, to: to}
    if recovered?, do: Map.put(entry, :recovered, true), else: entry
  end

  defp skipped(workspace, reason),
    do: %{id: workspace.id, repo: workspace.repo, path: workspace.path, reason: reason}

  # The direct-lane rows that do not point at their listed checkout.
  defp old_direct_rows do
    Repo.all(
      from w in Workspace,
        where: w.type == "repo" and w.lane == "direct" and is_nil(w.removed_at),
        order_by: [w.inserted_at, w.id]
    )
    |> Enum.reject(&Workspaces.same_path?(&1.path, Workspaces.repo_path(&1.repo)))
  end

  defp repoint(workspace, dry_run?) do
    case Workspaces.repoint_direct(workspace, dry_run: dry_run?, idle_only: true) do
      {:moved, from, moved} ->
        {:moved, %{id: moved.id, repo: moved.repo, from: from, to: moved.path}}

      {:ok, _unchanged} ->
        {:skipped, skipped(workspace, :unchanged)}

      {:error, reason} ->
        {:skipped, skipped(workspace, reason)}
    end
  end

  defp make_dir(path) do
    with {:error, reason} <- File.mkdir_p(path), do: {:error, {:file, path, reason}}
  end
end
