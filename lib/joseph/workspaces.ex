defmodule Joseph.Workspaces do
  @moduledoc """
  Workspaces: where sessions work. The server creates them and removes
  them; a session only ever refers to one by ID.

  Two types exist so far:

    * `scratch` is an empty directory under the scratch location. It is
      removed when the last session that used it is archived, or once
      every session that used it has been finished for `ttl` seconds.
    * `repo` is a git worktree, on its own branch, of a repository listed
      under `config :joseph, :repos` (a map of name to the path of a
      checkout). It is removed when the last session that used it is
      archived. The branch stays. Listing a repository also lets the
      server tell a harness to trust it, since agents are going to work
      on it.

  A repository's branch has one live worktree at a time, so asking for a
  `repo` workspace that already exists returns the one there is.

  Configuration, under `config :joseph, :workspaces`:

    * `:scratch_ttl` is the `ttl` given to new scratch areas, in seconds
      (default seven days).
    * `:sweep_interval` is how often, in milliseconds, expired scratch
      areas are looked for (default an hour). `nil` turns the sweep off.
  """

  import Ecto.Query

  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces.{Git, Workspace}

  @default_scratch_ttl 7 * 24 * 60 * 60
  @gh_timeout 10_000

  def get(nil), do: nil
  def get(id), do: Repo.get(Workspace, id)

  @doc "The path of the configured repository called `name`, or `nil`."
  def repo_path(name), do: :joseph |> Application.get_env(:repos, %{}) |> Map.get(name)

  @doc "Workspaces whose directories still exist, oldest first."
  def list do
    Repo.all(from w in Workspace, where: is_nil(w.removed_at), order_by: [w.inserted_at, w.id])
  end

  @doc """
  Creates the workspace that `spec` describes: `%{type: "scratch"}`, or
  `%{type: "repo", repo: name}` with an optional `:branch`.

  Without a branch, the branch is named after `opts[:name]` (the task's
  name), or `joseph-` and a few random characters when there is no name
  that would do.
  """
  def create(spec, opts \\ [])

  def create(%{type: "scratch"}, opts) do
    id = Ecto.UUID.generate()
    path = Path.join(Paths.get(:scratch), id)

    with :ok <- make_dir(path) do
      ttl = opts[:scratch_ttl] || scratch_ttl()
      Repo.insert(%Workspace{id: id, type: "scratch", path: path, ttl: ttl})
    end
  end

  def create(%{type: "repo", repo: repo} = spec, opts) when is_binary(repo) do
    with {:ok, source} <- source(repo),
         {:ok, branch} <- branch(spec[:branch], opts[:name]) do
      case live_worktree(repo, branch) do
        %Workspace{} = workspace -> {:ok, workspace}
        nil -> add_worktree(source, repo, branch)
      end
    end
  end

  def create(%{type: "repo"}, _opts), do: {:error, :repo_required}

  def create(%{type: type}, _opts) when is_binary(type),
    do: {:error, {:unsupported_workspace_type, type}}

  def create(_spec, _opts), do: {:error, :invalid_workspace}

  @doc """
  The session that holds the workspace now, if any: one whose agent has
  started, or failing that the oldest one waiting to start.
  """
  def active_session(%Workspace{id: id}) do
    closed = Session.closed_statuses()

    Repo.one(
      from s in Session,
        where: s.workspace_id == ^id and s.status not in ^closed,
        order_by: [fragment("? = 'queued'", s.status), s.created_at, s.id],
        limit: 1
    )
  end

  @doc """
  What a `repo` workspace's worktree holds that exists nowhere else: see
  `Joseph.Workspaces.Git.unsaved/2`. Returns `nil` for any other workspace
  and for a worktree that is no longer there, which have nothing to check.
  """
  def unsaved(%Workspace{type: "repo", removed_at: nil, path: path, branch: branch}) do
    if File.dir?(path), do: Git.unsaved(path, branch)
  end

  def unsaved(_workspace), do: nil

  @doc """
  The address of the pull request for a `repo` workspace's branch, as the
  `gh` command reports it, or `nil`. It is `nil` whenever there is nothing
  to ask or no answer comes: no `gh`, `gh` not logged in, no pull request,
  or no reply within a few seconds.

  `config :joseph, :gh` names the command, and `false` turns the lookup
  off.
  """
  def pull_request(%Workspace{type: "repo", removed_at: nil, path: path, branch: branch})
      when is_binary(branch) do
    with command when is_binary(command) <- Application.get_env(:joseph, :gh, "gh"),
         gh when is_binary(gh) <- System.find_executable(command),
         true <- File.dir?(path),
         # A branch that was never pushed has no pull request to find.
         true <- Git.pushed?(path, branch) do
      task = Task.async(fn -> gh_pr_url(gh, path, branch) end)

      case Task.yield(task, @gh_timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, {output, 0}} -> web_address(String.trim(output))
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def pull_request(_workspace), do: nil

  defp gh_pr_url(gh, path, branch) do
    System.cmd(gh, ["pr", "view", branch, "--json", "url", "--jq", ".url"],
      cd: path,
      stderr_to_stdout: true,
      env: [{"GH_PROMPT_DISABLED", "1"}, {"NO_COLOR", "1"}]
    )
  rescue
    error in ErlangError -> {Exception.message(error), 1}
  end

  @doc "`url` if it is an `http` or `https` address, or `nil`."
  def web_address(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and host not in [nil, ""] ->
        if String.match?(url, ~r/\s/), do: nil, else: url

      _ ->
        nil
    end
  end

  def web_address(_url), do: nil

  @doc """
  Removes the workspace's directory unless a session that is not archived
  still refers to it.

  Returns `{:removed, workspace}`, or `{:kept, reason}` when the directory
  is left alone. A worktree with changes that are not committed is kept,
  with git's message as the reason.
  """
  def release(%Workspace{removed_at: removed_at}) when removed_at != nil,
    do: {:kept, :already_removed}

  def release(%Workspace{promoted_at: promoted_at}) when promoted_at != nil,
    do: {:kept, :promoted}

  def release(%Workspace{} = workspace) do
    in_use? =
      Repo.exists?(
        from s in Session, where: s.workspace_id == ^workspace.id and s.status != "archived"
      )

    if in_use?, do: {:kept, :in_use}, else: remove(workspace)
  end

  @doc """
  Removes every scratch area whose sessions have all been finished for
  longer than its `ttl`, and every worktree that was kept at archive and
  can now be removed. Each removal is noted in the logs of the sessions
  that used the workspace. Returns the workspaces removed.
  """
  def sweep(now \\ DateTime.utc_now()) do
    scratch =
      Repo.all(
        from w in Workspace,
          where: w.type == "scratch" and is_nil(w.removed_at) and is_nil(w.promoted_at)
      )

    for workspace <- scratch, expired?(workspace, now), reduce: [] do
      removed ->
        case remove(workspace) do
          {:removed, workspace} ->
            note_removal(workspace, "scratch_ttl")
            [workspace | removed]

          {:kept, _reason} ->
            removed
        end
    end
    |> Enum.reverse()
    |> Kernel.++(sweep_worktrees())
  end

  # A worktree that was kept when its last session was archived, because
  # it had work that was not committed, is tried again.
  defp sweep_worktrees do
    worktrees =
      Repo.all(
        from w in Workspace,
          where: w.type == "repo" and is_nil(w.removed_at) and is_nil(w.promoted_at)
      )

    for workspace <- worktrees,
        ever_used?(workspace),
        {:removed, workspace} <- [release(workspace)] do
      note_removal(workspace, "retried")
      workspace
    end
  end

  defp ever_used?(workspace) do
    Repo.exists?(from s in Session, where: s.workspace_id == ^workspace.id)
  end

  defp expired?(%Workspace{ttl: nil}, _now), do: false

  defp expired?(%Workspace{} = workspace, now) do
    sessions = Repo.all(from s in Session, where: s.workspace_id == ^workspace.id)

    if Enum.all?(sessions, &Session.closed?/1) do
      last_used =
        sessions
        |> Enum.map(& &1.updated_at)
        |> Enum.max(DateTime, fn -> workspace.inserted_at end)

      DateTime.diff(now, last_used) > workspace.ttl
    else
      false
    end
  end

  defp note_removal(workspace, reason) do
    for id <- Repo.all(from s in Session, where: s.workspace_id == ^workspace.id, select: s.id) do
      Sessions.append_event(id, %{
        type: "workspace_removed",
        sender: "server",
        payload: %{workspace_id: workspace.id, path: workspace.path, reason: reason}
      })
    end
  end

  defp remove(%Workspace{type: "scratch", path: path} = workspace) do
    case File.rm_rf(path) do
      {:ok, _} -> mark_removed(workspace)
      {:error, reason, file} -> {:kept, {:file, file, reason}}
    end
  end

  defp remove(%Workspace{type: "repo", repo: repo, path: path} = workspace) do
    with {:ok, source} <- source(repo),
         :ok <- Git.remove_worktree(source, path) do
      mark_removed(workspace)
    else
      {:error, reason} -> {:kept, reason}
    end
  end

  defp remove(%Workspace{}), do: {:kept, :not_removable}

  defp mark_removed(workspace) do
    {:removed,
     workspace |> Ecto.Changeset.change(removed_at: DateTime.utc_now()) |> Repo.update!()}
  end

  defp add_worktree(source, repo, branch) do
    id = Ecto.UUID.generate()
    # The ID keeps apart two branches whose names differ only in a slash.
    name = String.replace(branch, "/", "-") <> "-" <> String.slice(id, 0, 8)
    path = Path.join([Paths.get(:workspaces), repo, name])

    with :ok <- make_dir(Path.dirname(path)),
         :ok <- Git.add_worktree(source, path, branch) do
      insert_worktree(source, %Workspace{
        id: id,
        type: "repo",
        path: path,
        repo: repo,
        branch: branch
      })
    end
  end

  # Another caller can make a worktree for the same branch at the same
  # moment. The unique index lets one of them through.
  defp insert_worktree(source, workspace) do
    changeset =
      workspace |> Ecto.Changeset.change() |> Ecto.Changeset.unique_constraint([:repo, :branch])

    with {:error, _changeset} <- Repo.insert(changeset) do
      Git.remove_worktree(source, workspace.path)
      {:error, {:workspace_exists, workspace.repo, workspace.branch}}
    end
  end

  defp live_worktree(repo, branch) do
    Repo.one(
      from w in Workspace,
        where:
          w.type == "repo" and w.repo == ^repo and w.branch == ^branch and is_nil(w.removed_at)
    )
  end

  defp source(repo) do
    path = repo_path(repo)

    cond do
      path == nil -> {:error, {:unknown_repo, repo}}
      Git.repository?(path) -> {:ok, path}
      true -> {:error, {:not_a_repository, path}}
    end
  end

  defp branch(nil, name) do
    slug = (name || "") |> String.replace(~r/[^A-Za-z0-9._-]+/, "-") |> String.trim("-")

    if slug != "" and Git.valid_branch?(slug) do
      {:ok, slug}
    else
      {:ok, "joseph-" <> (Ecto.UUID.generate() |> String.slice(0, 8))}
    end
  end

  defp branch(branch, _name) when is_binary(branch) do
    if Git.valid_branch?(branch), do: {:ok, branch}, else: {:error, {:invalid_branch, branch}}
  end

  defp branch(_branch, _name), do: {:error, :invalid_workspace}

  defp make_dir(path) do
    with {:error, reason} <- File.mkdir_p(path), do: {:error, {:file, path, reason}}
  end

  defp scratch_ttl do
    :joseph
    |> Application.get_env(:workspaces, [])
    |> Keyword.get(:scratch_ttl, @default_scratch_ttl)
  end
end
