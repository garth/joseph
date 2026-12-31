defmodule Joseph.Workspaces do
  @moduledoc """
  Workspaces: where sessions work. The server creates them and removes
  them; a session only ever refers to one by ID.

  There are four types:

    * `scratch` is an empty directory under the scratch location. It is
      removed when the last session that used it has been archived for
      the grace period (`Joseph.Sessions.Cleanup`), or once every session
      that used it has been finished for `ttl` seconds and none is in
      that grace period.
    * `repo` is a place to work on a repository listed under
      `config :joseph, :repos`: a map of name to the path of a checkout,
      or to a map with `:path` and `:mode`. Listing a repository also lets
      the server tell a harness to trust it, since agents are going to
      work on it. A `repo` workspace is on one of two lanes:

        * the branch lane is a git worktree of the listed checkout, on a
          branch of its own, at `<workspaces>/<name>/worktrees/<branch>-<id>`
          (`worktrees_dir/1`). It is removed when the last session that
          used it has been archived for the grace period. The branch
          stays. A new task on the same branch while the worktree is still
          there works in that worktree. A worktree made before that layout
          is at `<workspaces>/<name>/<branch>-<id>`: every operation uses
          the path its row stores, so it works where it is until
          `Joseph.Workspaces.Layout.relocate/0` moves it.
        * the direct lane is the repository's default branch, in the
          listed checkout itself. There is one for each repository and it
          is never removed, so tasks take turns in it. `prepare/1` checks
          that it is as a finished task leaves it and brings it up to date
          with the remote before each task's agent starts. A row made
          before this points at a clone Joseph kept at
          `<workspaces>/<name>/direct`; `prepare/1` points it at the
          listed checkout (`repoint_direct/2`).

      The repository's git mode says which lanes are open: `branch` (task
      branches only), `direct` (the default branch only) or `mixed` (the
      request chooses, and gets the branch lane when it does not say). A
      repository that names no mode has the policy's `workspaces.git_mode`,
      which is `mixed` unless AGENTS.md says otherwise.
    * `named` is a directory in the vault's `workspaces` folder that is
      kept from one task to the next, such as `research/espresso`. The
      server never removes it; the user does. `promote/2` turns a scratch
      area into one.
    * `none` is no directory at all, for a task that only uses tools. Its
      agent still has to start somewhere, so it gets an empty directory
      that is removed when the task has been archived for the grace
      period.

  A repository's branch has one live worktree at a time, and a name has
  one named workspace, so asking for a `repo` or `named` workspace that
  already exists returns the one there is.

  Configuration, under `config :joseph, :workspaces`:

    * `:scratch_ttl` is the `ttl` given to new scratch areas, in seconds
      (default seven days).
    * `:sweep_interval` is how often, in milliseconds, expired scratch
      areas are looked for (default an hour). `nil` turns the sweep off.
  """

  import Ecto.Query

  require Logger

  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Vault
  alias Joseph.Workspaces.{Copy, Git, Workspace}
  alias Joseph.Workspaces.Git.{Dirs, Hosts}

  @default_scratch_ttl 7 * 24 * 60 * 60

  def get(nil), do: nil
  def get(id), do: Repo.get(Workspace, id)

  @modes ~w(branch direct mixed)

  @doc "The git modes a repository can have."
  def modes, do: @modes

  @doc "The path of the configured repository called `name`, or `nil`."
  def repo_path(name) do
    with {path, _mode} <- repo_entry(name), do: path
  end

  @doc """
  The git mode of the configured repository called `name`: its own, or
  `default` when it names none, or failing that the policy's
  `workspaces.git_mode`.
  """
  def repo_mode(name, default \\ nil) do
    case repo_entry(name) do
      {_path, mode} when is_binary(mode) -> mode
      _ -> default || Joseph.Policy.git_mode()
    end
  end

  @doc "The configured repositories, by name, each with its `:name` and git `:mode`."
  def repos(default \\ nil) do
    names = :joseph |> Application.get_env(:repos, %{}) |> Map.keys() |> Enum.sort()
    for name <- names, do: %{name: name, mode: repo_mode(name, default)}
  end

  # A repository is listed as a path, or as a map or keyword list with
  # `:path` and `:mode`.
  defp repo_entry(name) do
    case :joseph |> Application.get_env(:repos, %{}) |> Map.get(name) do
      nil -> nil
      path when is_binary(path) -> {path, nil}
      entry -> {entry[:path], entry[:mode] && to_string(entry[:mode])}
    end
  end

  @doc "Workspaces whose directories still exist, oldest first."
  def list do
    Repo.all(from w in Workspace, where: is_nil(w.removed_at), order_by: [w.inserted_at, w.id])
  end

  @doc """
  Creates the workspace that `spec` describes: `%{type: "scratch"}`,
  `%{type: "none"}`, `%{type: "named", name: name}`, or
  `%{type: "repo", repo: name}` with an optional `:branch` and `:lane`.

  The repository's git mode decides the lane of a `repo` workspace.
  `opts[:git_mode]` is the mode of a repository that names none.

    * `branch`: the branch lane. A request for the direct lane is an
      error.
    * `direct`: the direct lane. A request for the branch lane, or one
      that names a branch, is an error.
    * `mixed`: the lane the request names, and the branch lane when it
      names none.

  On the branch lane without a branch, the branch is named after
  `opts[:name]` (the task's name), or `joseph-` and a few random
  characters when there is no name that would do. A new branch is cut from
  the remote's default branch as it is after a fetch, and from the
  checkout's current commit when the repository has no remote. The default
  branch itself cannot be a task branch.

  The direct lane's workspace is the listed checkout. `prepare/1` checks
  it and brings it up to date.

  The name of a named workspace is a path of one or more parts, such as
  `research/espresso`. Each part begins with a letter or a digit and goes
  on with letters, digits, `.`, `_` and `-`. One named workspace cannot be
  inside another.
  """
  def create(spec, opts \\ [])

  def create(%{type: "scratch"}, opts) do
    id = Ecto.UUID.generate()
    path = Path.join(Paths.get(:scratch), id)

    with :ok <- not_lost(Path.dirname(path)),
         :ok <- make_dir(path) do
      ttl = opts[:scratch_ttl] || scratch_ttl()
      Repo.insert(%Workspace{id: id, type: "scratch", path: path, ttl: ttl})
    end
  end

  def create(%{type: "repo", repo: repo} = spec, opts) when is_binary(repo) do
    with {:ok, source} <- source(repo),
         {:ok, lane} <- lane(repo, spec[:lane], spec[:branch], opts[:git_mode]) do
      sandbox? = opts[:sandbox] == true

      case lane do
        # The sandbox cannot hold the listed checkout apart, so nothing is
        # done to it for a task that could not start there.
        "direct" when sandbox? ->
          {:error, {:sandbox, :direct_lane}}

        "direct" ->
          direct(source, repo)

        "branch" ->
          with {:ok, branch} <- branch(spec[:branch], opts[:name]) do
            branch_worktree(source, repo, branch, sandbox?, 3)
          end
      end
    end
  end

  def create(%{type: "repo"}, _opts), do: {:error, :repo_required}

  def create(%{type: "named", name: name}, _opts) when is_binary(name) do
    with {:ok, vault_path, path} <- named_path(name) do
      Vault.locked(:workspaces, fn ->
        case live_named(vault_path) do
          # The user may have deleted the directory since.
          %Workspace{} = workspace -> with :ok <- make_dir(path), do: {:ok, workspace}
          nil -> add_named(name, vault_path, path)
        end
      end)
    end
  end

  def create(%{type: "named"}, _opts), do: {:error, :name_required}

  def create(%{type: "none"}, _opts), do: Repo.insert(%Workspace{type: "none"})

  def create(%{type: type}, _opts) when is_binary(type),
    do: {:error, {:unsupported_workspace_type, type}}

  def create(_spec, _opts), do: {:error, :invalid_workspace}

  @doc """
  The workspace that `create/2` would give for `spec` and that exists
  already, without making anything: the live named workspace of that
  name, or `nil`. Every other kind of workspace is made new.
  """
  def existing(%{type: "named", name: name}) when is_binary(name) do
    case named_path(name) do
      {:ok, vault_path, _path} -> live_named(vault_path)
      _invalid -> nil
    end
  end

  def existing(_spec), do: nil

  @doc """
  Turns a scratch area into the named workspace `name`: its directory
  moves into the vault, and the server no longer removes it.

  The area must have no session still at work in it, since its directory
  moves, and `name` must be free. The move is noted in the logs of the
  sessions that used the area. Returns `{:ok, workspace}` or
  `{:error, reason}`.
  """
  def promote(%Workspace{removed_at: removed_at}, _name) when removed_at != nil,
    do: {:error, :workspace_removed}

  def promote(%Workspace{type: "scratch"} = workspace, name) when is_binary(name) do
    with {:ok, vault_path, path} <- named_path(name) do
      # The clean-up may be removing the area at this moment, from a copy
      # of the row it read before; the row is read again under the lock
      # that removal takes too, so one of them finds the other's work done.
      # That lock comes first, so that waiting for a slow removal does not
      # hold the vault's, which every named workspace needs.
      locked(workspace, fn ->
        Vault.locked(:workspaces, fn ->
          case get(workspace.id) do
            %Workspace{removed_at: nil, type: "scratch"} = workspace ->
              cond do
                active_session(workspace) != nil -> {:error, :workspace_in_use}
                overlapping(vault_path) != nil -> {:error, {:name_taken, name}}
                match?({:ok, _}, File.lstat(path)) -> {:error, {:name_taken, name}}
                true -> move_into_vault(workspace, name, vault_path, path)
              end

            %Workspace{removed_at: nil, type: type} ->
              {:error, {:not_scratch, type}}

            _removed ->
              {:error, :workspace_removed}
          end
        end)
      end)
    end
  end

  def promote(%Workspace{type: "scratch"}, _name), do: {:error, :name_required}
  def promote(%Workspace{type: type}, _name), do: {:error, {:not_scratch, type}}

  @doc """
  The directory a session with no workspace of its own starts in: one
  under the scratch location, named after the session.
  """
  def private_dir(session_id), do: Path.join(Paths.get(:scratch), session_id)

  @doc """
  The session that holds the workspace now, if any: one whose agent has
  started, or failing that the oldest one waiting to start. In a task
  branch's worktree only a session that asked for the branch the row names
  now counts: one that asked for the branch the worktree had before it was
  relabelled will fail its check before it starts, and a request for the
  new branch must not join it.
  """
  def active_session(%Workspace{id: id} = workspace) do
    closed = Session.closed_statuses()

    query =
      from s in Session,
        where: s.workspace_id == ^id and s.status not in ^closed,
        order_by: [fragment("? = 'queued'", s.status), s.created_at, s.id],
        limit: 1

    case task_branch(workspace) do
      nil -> Repo.one(query)
      branch -> Repo.one(where(query, [s], s.branch == ^branch))
    end
  end

  @doc """
  What a `repo` workspace's worktree holds that exists nowhere else: see
  `Joseph.Workspaces.Git.unsaved/2`. Returns `nil` for any other workspace
  and for a worktree that is no longer there, which have nothing to check.

  On the direct lane the checkout is the listed one, which holds a local
  branch for every task branch, so "on no other local branch" is no test
  there: a commit on the default branch counts until the remote's default
  branch has it, whichever other branch contains it too.
  """
  def unsaved(%Workspace{type: "repo", lane: "direct", removed_at: nil, path: path} = workspace) do
    if File.dir?(path), do: direct_unsaved(path, workspace.branch)
  end

  # A task's own repository is asked by itself, with git confined to it.
  def unsaved(%Workspace{type: "repo", copy: true, removed_at: nil, path: path} = workspace) do
    if File.dir?(path) do
      case source(workspace.repo) do
        {:ok, source} -> Copy.unsaved(source, path, workspace.branch)
        {:error, _reason} -> {:error, {:git, "the repository is not listed any more"}}
      end
    end
  end

  def unsaved(%Workspace{type: "repo", removed_at: nil, path: path, branch: branch}) do
    if File.dir?(path), do: Git.unsaved(path, branch)
  end

  def unsaved(_workspace), do: nil

  defp direct_unsaved(path, branch) do
    remote = Git.remote(path)
    revs = ["HEAD" | if(branch && Git.branch_exists?(path, branch), do: [branch], else: [])]

    with {:ok, uncommitted} <- Git.uncommitted(path),
         {:ok, count} <- Git.lacking(path, Enum.uniq(revs), remote, branch) do
      {:ok, %{uncommitted: uncommitted, unpushed: count, remote?: remote != nil}}
    end
  end

  @doc """
  The address of the pull request for a `repo` workspace's branch, as the
  `gh` command reports it, or `nil`. It is `nil` whenever there is nothing
  to ask or no answer comes: no `gh`, `gh` not logged in, no pull request,
  or no reply within a few seconds.

  `gh` runs away from the worktree, since it would run git there, and is
  told the repository by name instead. The name comes from the address of
  the remote `upstream`, `github` or the one pushed to, in the order `gh`
  itself prefers them.

  The remotes, and whether the branch was pushed, are read in the listed
  checkout (`repo_path/1`) and not in the worktree. A worktree shares
  both with it, and a task can write the files in its worktree's folder
  that say which repository it belongs to. A repository that is no
  longer listed has no pull request to find.

  `config :joseph, :gh` names the command, and `false` turns the lookup
  off.
  """
  def pull_request(%Workspace{lane: "direct"}), do: nil

  def pull_request(%Workspace{type: "repo", removed_at: nil, path: path, branch: branch} = ws)
      when is_binary(branch) do
    with command when is_binary(command) <- Application.get_env(:joseph, :gh, "gh"),
         gh when is_binary(gh) <- System.find_executable(command),
         true <- File.dir?(path),
         source when is_binary(source) <- repo_path(ws.repo),
         # A branch that was never pushed has no pull request to find.
         true <- Git.pushed?(source, branch),
         repo when is_binary(repo) <- github_repo(source) do
      case gh_pr_url(gh, repo, branch) do
        {output, 0} -> web_address(String.trim(output))
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  def pull_request(_workspace), do: nil

  @doc """
  Opens a pull request for the workspace's branch against `base`, with
  `gh` as `pull_request/1` runs it, and gives `{:ok, url}`. `:none` when
  there is nothing to open one with or on: `gh` turned off or missing, or
  a remote that is not a repository `gh` knows. `:failed` when `gh` did
  not open it or gave no answer. `:unknown_address` when it opened one and
  gave no address on the remote's host, as a GitHub Enterprise server
  does whose web pages have another host name than its git address.

  The title and the text are the task's. They go to `gh` as values of
  their options, so neither is read as an option. `target` is the
  repository it is opened in and `pushed` the one the branch is in, both
  as `repo_name/1` gives them.
  """
  def open_pull_request(
        %Workspace{type: "repo", branch: branch},
        target,
        pushed,
        base,
        title,
        body
      )
      when is_binary(branch) and is_binary(target) and is_binary(pushed) do
    with {host, _, _} = repo <- parts(target),
         {^host, owner, _} = from <- parts(pushed),
         command when is_binary(command) <- Application.get_env(:joseph, :gh, "gh"),
         gh when is_binary(gh) <- System.find_executable(command) do
      # A branch pushed to a fork is named with the fork's owner.
      head = if from == repo, do: branch, else: owner <> ":" <> branch

      args =
        ["pr", "create", "--repo", full(repo), "--head", head, "--base", base] ++
          ["--title=" <> title, "--body=" <> body]

      case gh(gh, args, Application.get_env(:joseph, :gh_create_timeout, 30_000)) do
        {output, 0} ->
          output
          |> String.split("\n", trim: true)
          |> Enum.find_value(:unknown_address, fn line ->
            if url = pull_address(String.trim(line), repo), do: {:ok, url}
          end)

        _ ->
          :failed
      end
    else
      _ -> :none
    end
  end

  @doc """
  The address of the open pull request in the repository `target` from the
  workspace's branch, in the repository `pushed`, against `base`, or
  `nil`. `gh` is asked
  for the open pull requests of that branch and base, and one counts
  only when its branch, the repository that branch is in and its base
  are exactly those. So a branch whose name is also a pull request's
  number, or another repository's branch of the same name, finds
  nothing.
  """
  def open_pull_request_of(%Workspace{type: "repo", branch: branch}, target, pushed, base)
      when is_binary(branch) and is_binary(target) and is_binary(pushed) and is_binary(base) do
    with {host, _, _} = repo <- parts(target),
         {^host, owner, name} <- parts(pushed),
         command when is_binary(command) <- Application.get_env(:joseph, :gh, "gh"),
         gh when is_binary(gh) <- System.find_executable(command),
         args =
           [
             "pr",
             "list",
             "--repo",
             full(repo),
             "--head",
             branch,
             "--base",
             base,
             "--state",
             "open"
           ] ++
             ["--limit", "100", "--json"] ++
             ["url,headRefName,baseRefName,headRepository,headRepositoryOwner"],
         {output, 0} <- gh(gh, args, Application.get_env(:joseph, :gh_timeout, 10_000)),
         {:ok, found} when is_list(found) <- Jason.decode(output) do
      Enum.find_value(found, fn
        %{"headRefName" => ^branch, "baseRefName" => ^base, "url" => url} = pull
        when is_binary(url) ->
          if same_name?(get_in(pull, ["headRepositoryOwner", "login"]), owner) and
               same_name?(get_in(pull, ["headRepository", "name"]), name),
             do: pull_address(url, repo)

        _other ->
          nil
      end)
    else
      _ -> nil
    end
  end

  def open_pull_request_of(_workspace, _target, _pushed, _base), do: nil

  defp same_name?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same_name?(_a, _b), do: false

  # A repository's host, owner and name, from what `repo_name/1` gives,
  # which leaves GitHub's own host out. `gh` is always told the host: a
  # bare name is one on whichever host its own settings say.
  defp parts(repo) do
    case String.split(repo, "/") do
      [owner, name] -> {"github.com", owner, name}
      [host, owner, name] -> {host, owner, name}
      _other -> nil
    end
  end

  defp full({host, owner, name}), do: "#{host}/#{owner}/#{name}"

  # The address of a pull request, when it is one on that host. Its
  # repository may have another name than the one asked for: GitHub answers
  # for a repository that was renamed with the new name.
  defp pull_address(url, {host, _owner, _name}) do
    with url when is_binary(url) <- web_address(url),
         %URI{host: there, path: "/" <> path} <- URI.parse(url),
         true <- same_name?(there, host),
         [_owner, _name, "pull", number] <- String.split(path, "/"),
         true <- number =~ ~r/\A[1-9][0-9]*\z/ do
      url
    else
      _other -> nil
    end
  end

  defp github_repo(path) do
    with remote when is_binary(remote) <- pull_request_remote(path),
         do: repo_name(Git.remote_url(path, remote))
  end

  @doc """
  The remote of the checkout at `path` whose repository `gh` opens and
  looks up pull requests in: `upstream`, `github` or the one pushed to,
  the first whose address names a repository `gh` knows. `nil` for none.
  """
  def pull_request_remote(path) do
    ["upstream", "github", Git.remote(path)]
    |> Enum.reject(&is_nil/1)
    |> Enum.find(fn remote ->
      with url when is_binary(url) <- Git.remote_url(path, remote), do: repo_name(url) != nil
    end)
  end

  @doc """
  The repository a remote's address names, as `gh --repo` takes it:
  `owner/name`, with the host before it when that is not `github.com`.
  `nil` for an address that names none, and for another host while the
  server has a GitHub token in its environment, which `gh` would send
  there. `GH_HOST` names a host it may be sent to.
  """
  def repo_name(url) when is_binary(url) do
    part = "[A-Za-z0-9_][A-Za-z0-9._-]*"

    with [_, host, owner, name] <-
           Regex.run(
             ~r{\A(?:(?:https?|ssh|git)://(?:[^/@\s]+@)?|[^/@:\s]+@)([A-Za-z0-9.-]+)(?::\d+/|[:/])/?(#{part})/(#{part}?)(?:\.git)?/?\z},
             url
           ) do
      host = String.downcase(host)

      cond do
        host in ["github.com", "ssh.github.com"] -> "#{owner}/#{name}"
        gh_host?(host) -> "#{host}/#{owner}/#{name}"
        true -> nil
      end
    end
  end

  defp gh_host?(host) do
    System.get_env("GH_HOST") == host or
      Enum.all?(
        ~w(GH_TOKEN GITHUB_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN),
        &(System.get_env(&1) in [nil, ""])
      )
  end

  defp gh_pr_url(gh, repo, branch) do
    gh(
      gh,
      ["pr", "view", branch, "--repo", repo, "--json", "url", "--jq", ".url"],
      Application.get_env(:joseph, :gh_timeout, 10_000)
    )
  end

  defp gh(gh, args, timeout) do
    case Joseph.Command.run(gh, args,
           cd: "/",
           stderr_to_stdout: true,
           env: [{"GH_PROMPT_DISABLED", "1"}, {"NO_COLOR", "1"}],
           timeout: timeout
         ) do
      :timeout -> {"", 1}
      {output, status} -> {output, status}
    end
  rescue
    error in ErlangError -> {Exception.message(error), 1}
  end

  @doc """
  Whether the pull request at `url` is `:open`, `:merged` or `:closed`, as
  the `gh` command reports it, or `:unknown` when no answer comes: no
  `gh`, `gh` not logged in, an address that is not a pull request's, or
  no reply within a few seconds.

  The address is a task's own word (`complete_task`), so it is never
  handed to `gh` as it is. `gh` is given the pull request's number and
  the repository's name, and only for a host `repo_name/1` allows.
  """
  def pull_request_state(url) when is_binary(url) do
    with [_, base, number] <-
           Regex.run(~r{\A(https://[^/\s]+/[^/\s]+/[^/\s]+)/pull/(\d+)(?:[/?#]\S*)?\z}, url),
         repo when is_binary(repo) <- repo_name(base),
         {output, 0} <- gh_pr_view(repo, number, ["--json", "state", "--jq", ".state"]) do
      case String.trim(output) do
        "OPEN" -> :open
        "MERGED" -> :merged
        "CLOSED" -> :closed
        _ -> :unknown
      end
    else
      _ -> :unknown
    end
  end

  def pull_request_state(_url), do: :unknown

  @doc """
  The address of a pull request on github.com as the "Needs you" list
  keeps it, without anything that follows the number, so that two
  addresses of one pull request are the same text. `nil` for any other
  address: `gh` connects to any host it is given, so a repository
  elsewhere is never asked about, whatever `GH_HOST` says.
  """
  def github_pull_request(url) do
    with {repo, number} <- github_pull(url), do: "https://#{repo}/pull/#{number}"
  end

  # The repository, as `github.com/owner/name`, and the number.
  defp github_pull(url) when is_binary(url) do
    part = "[A-Za-z0-9_][A-Za-z0-9._-]*"

    with [_, repo, number] <-
           Regex.run(
             ~r{\Ahttps://(?i:github\.com)/(#{part}/#{part})/pull/(\d+)(?:[/?#]\S*)?\z},
             url
           ),
         do: {"github.com/" <> repo, number}
  end

  defp github_pull(_url), do: nil

  @doc """
  What GitHub says of the pull request at `url`, for the "Needs you"
  list: `:merged`, `:closed`, or `{:open, word, head}`, where the word is
  `draft`, `pending` (a check is still running), `failed` (a check
  failed), `passed` or `open` (it has no checks, or only ones that wait
  for an approval), and `head` the full hash of the commit it is about.
  `:unknown` when no answer comes, as for `pull_request_state/1`, for an
  address `github_pull_request/1` refuses, and for an answer that cannot
  be read, which is logged. An answer without the head is `:unknown` too,
  because nobody could say which commits they agreed to.

  `gh` is given the repository with `github.com` before its name, so that
  it asks there and not the host `GH_HOST` names.
  """
  def pull_request_review(url) do
    with {repo, number} <- github_pull(url),
         {output, 0} <-
           gh_pr_view(repo, number, ["--json", "state,isDraft,statusCheckRollup,headRefOid"]),
         # The answer is the line of JSON; gh can put a hint before or after it.
         line = output |> String.split("\n") |> Enum.find("", &String.starts_with?(&1, "{")),
         {:ok, %{"state" => state} = pull} <- Jason.decode(line) do
      checks = pull["statusCheckRollup"] |> List.wrap() |> Enum.map(&check/1)
      head = pull["headRefOid"]

      cond do
        state == "MERGED" -> :merged
        state == "CLOSED" -> :closed
        state != "OPEN" or not commit?(head) -> :unknown
        pull["isDraft"] == true -> {:open, "draft", head}
        :running in checks -> {:open, "pending", head}
        :failed in checks -> {:open, "failed", head}
        :passed in checks -> {:open, "passed", head}
        true -> {:open, "open", head}
      end
    else
      _ -> :unknown
    end
  rescue
    error ->
      Logger.warning(
        "GitHub's answer about a pull request could not be read: " <>
          Joseph.Failure.describe(:error, error, __STACKTRACE__)
      )

      :unknown
  end

  defp commit?(head),
    do: is_binary(head) and head =~ ~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/

  # A check run has a status and then a conclusion; a commit status has
  # only a state. A run that waits for an approval, of a deployment say,
  # is neither running nor failed: it may wait for the user's own yes.
  defp check(%{"status" => "WAITING"}), do: :waiting
  defp check(%{"status" => status}) when status not in [nil, "", "COMPLETED"], do: :running
  defp check(%{"state" => state}) when state in ["PENDING", "EXPECTED"], do: :running

  defp check(check) do
    if (check["conclusion"] || check["state"]) in ~w(SUCCESS NEUTRAL SKIPPED),
      do: :passed,
      else: :failed
  end

  defp gh_pr_view(repo, number, query) do
    with command when is_binary(command) <- Application.get_env(:joseph, :gh, "gh"),
         gh when is_binary(gh) <- System.find_executable(command) do
      Joseph.Command.run(
        gh,
        ["pr", "view", number, "--repo", repo] ++ query,
        cd: "/",
        stderr_to_stdout: true,
        env: [{"GH_PROMPT_DISABLED", "1"}, {"NO_COLOR", "1"}],
        timeout: Application.get_env(:joseph, :gh_timeout, 10_000)
      )
    end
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
  Removes the workspace's directory unless a session still uses it: one
  that is not archived, or an archived one whose files are kept for the
  grace period after its archive (`cleaned_up_at` not yet set; see
  `Joseph.Sessions.Cleanup`).

  Returns `{:removed, workspace}`, or `{:kept, reason}` when the directory
  is left alone. A worktree with changes that are not committed is kept,
  with git's message as the reason.
  """
  def release(%Workspace{} = workspace) do
    # `workspace` may be a copy read some time ago: since then the area may
    # have been promoted to a named workspace, or a new task may have
    # taken the worktree (`occupy/2`). Under the lock the row and the
    # sessions that hold it are as they are now, and stay so until the
    # directory is gone.
    locked(workspace, fn ->
      case get(workspace.id) do
        nil -> {:kept, :already_removed}
        workspace -> release_now(workspace)
      end
    end)
  end

  defp release_now(%Workspace{removed_at: removed_at}) when removed_at != nil,
    do: {:kept, :already_removed}

  defp release_now(%Workspace{type: "named"}), do: {:kept, :named}

  # The direct lane's checkout is for the next task too.
  defp release_now(%Workspace{lane: "direct"}), do: {:kept, :direct}

  defp release_now(%Workspace{} = workspace) do
    if in_use?(workspace), do: {:kept, :in_use}, else: remove(workspace)
  end

  @doc """
  What the user would lose if the server deleted the repository of the
  task's own that it kept (`remove/1` says why): `{:ok, %{lost: lost,
  unread: unread, ref: ref, state: state}}`, with `lost` and `unread` as
  `Joseph.Workspaces.Copy.look/3` gives them. The ref is where the
  listed checkout holds the last commit of its branch, or `nil` when it
  could not take it. The state is a digest of the whole folder
  (`Joseph.Workspaces.Copy.state/1`), so that a change the texts do not
  show makes another answer. `{:kept, reason}` for a workspace that is
  not such a repository, or that a session still uses.
  """
  def would_lose(%Workspace{} = workspace) do
    locked(workspace, fn ->
      with {:ok, workspace} <- kept_copy(workspace), do: {:ok, loss(workspace)}
    end)
  end

  @doc """
  Deletes a repository that the server kept, for a user who has seen what
  goes with it: `shown` is the answer of `would_lose/1` that they agreed
  to. When it is no longer the answer nothing is deleted, and `{:changed,
  loss}` gives the new one. An answer with anything `unread` does not say
  all that goes, so it takes `unknown: true` as well, for a user who was
  told what that is and agreed to it, and is `{:kept, :unknown}` without.
  `{:removed, workspace}` or `{:kept, reason}` otherwise, as for
  `release/1`.
  """
  def discard(%Workspace{} = workspace, shown, opts \\ []) do
    locked(workspace, fn ->
      with {:ok, workspace} <- kept_copy(workspace),
           :ok <- if(shown.unread == [] or opts[:unknown], do: :ok, else: {:kept, :unknown}),
           :ok <- discard_seen(workspace, shown) do
        mark_gone(workspace)
      end
    end)
  end

  defp discard_seen(workspace, shown) do
    seen = fn path ->
      case loss(%{workspace | path: path}) do
        ^shown -> {:ok, shown}
        loss -> {:changed, loss}
      end
    end

    if there?(workspace),
      do: Copy.delete(workspace.path, seen),
      else: with({:ok, _} <- seen.(workspace.path), do: :ok)
  end

  defp kept_copy(%Workspace{id: id}) do
    case get(id) do
      %Workspace{copy: true, removed_at: nil} = workspace ->
        with false <- in_use?(workspace),
             :there <- presence(workspace),
             :ok <- placed(workspace) do
          {:ok, workspace}
        else
          true -> {:kept, :in_use}
          :gone -> {:ok, workspace}
          {:error, reason} -> {:kept, reason}
        end

      %Workspace{removed_at: nil} ->
        {:kept, :not_removable}

      _gone ->
        {:kept, :already_removed}
    end
  end

  # Whether anything is at the workspace's path. What cannot be looked at
  # counts as there.
  defp there?(%Workspace{path: path}), do: File.lstat(path) != {:error, :enoent}

  defp loss(%Workspace{path: path, branch: branch} = workspace) do
    case there?(workspace) && source(workspace.repo) do
      false ->
        lost = [{"nothing that the server can see, as its folder is not there", []}]
        %{lost: lost, unread: [], ref: nil, state: nil}

      {:ok, source} ->
        # First, so that what changes while the server looks is noticed.
        state = Copy.state(path)
        %{id: id, lost: lost, unread: unread} = Copy.look(source, path, branch)
        %{lost: lost, unread: unread, ref: id && Copy.taken(path, id), state: state}

      {:error, reason} ->
        unread = ["everything in it, as the server cannot look: #{explain(reason)}"]
        %{lost: [], unread: unread, ref: nil, state: Copy.state(path)}
    end
  end

  @doc """
  Whether a session still uses the workspace: one that is not archived, or
  an archived one whose files are kept for the grace period after its
  archive (`cleaned_up_at` not yet set).
  """
  def in_use?(%Workspace{id: id}) do
    Repo.exists?(
      from s in Session,
        where: s.workspace_id == ^id,
        where: s.status != "archived" or is_nil(s.cleaned_up_at)
    )
  end

  @doc """
  Runs `fun` with the workspace as it is now, while nothing can remove or
  promote it, and returns what `fun` returns. A task that is given a
  workspace that already exists is created in it this way, so that the
  clean-up, which counts the sessions that hold a workspace before it
  removes the directory, either sees the new task or has finished first.
  Returns `{:error, :workspace_removed}`, without calling `fun`, when the
  workspace has been removed since it was read, or its directory is gone
  although the row says otherwise, as when the server stopped half way
  through removing it; the row is then put right. Returns
  `{:error, :workspace_changed}` when it is another type, or has another
  branch, than the copy given: a worktree relabelled with the branch it
  has checked out is no longer the one asked for. A task's own repository
  that could not be put back whole (`Joseph.Workspaces.Copy.put_back/1`)
  gives that error, and `fun` is not called. So does a directory that is
  not certainly gone, such as one the server cannot look at.
  """
  def occupy(%Workspace{} = workspace, fun) when is_function(fun, 1) do
    locked(workspace, fn ->
      case get(workspace.id) do
        %Workspace{removed_at: nil} = current ->
          # First, so that one that is put back only now is not missing.
          with :ok <- if(current.copy, do: Copy.put_back(current.path), else: :ok) do
            cond do
              missing?(current) ->
                with {:ok, _workspace} <- put_right_missing(current),
                     do: {:error, :workspace_removed}

              {current.type, current.branch} != {workspace.type, workspace.branch} ->
                {:error, :workspace_changed}

              true ->
                fun.(current)
            end
          end

        _removed ->
          {:error, :workspace_removed}
      end
    end)
  end

  @doc """
  The branch a task asks for when it is given `workspace`: a task branch's,
  or `nil` for any other workspace. The session keeps it, so that the
  check before its agent starts is against what it asked for, whatever the
  workspace's row says by then.
  """
  def task_branch(%Workspace{type: "repo", lane: lane, branch: branch}) when lane != "direct",
    do: branch

  def task_branch(_workspace), do: nil

  # Whether the directory of a scratch area or a task branch's worktree is
  # gone. The direct lane's is the listed checkout, and a named
  # workspace's is made again by `create/2`.
  defp missing?(%Workspace{type: "scratch", path: path}), do: not File.dir?(path)

  defp missing?(%Workspace{type: "repo", lane: lane, path: path}) when lane != "direct",
    do: not File.dir?(path)

  defp missing?(_workspace), do: false

  # A directory that went without its row saying so, because the server
  # stopped between the two. git's record of a worktree is pruned, so that
  # its branch can have a new one, and the sessions that used it are told.
  # A worktree that git still holds after the prune, as it does a locked
  # one (on a disk that is not mounted, say), may come back, and its branch
  # cannot have another worktree meanwhile, so its row stays as it is:
  # `{:error, {:worktree_held, path, branch}}`. So does the row of one that
  # git cannot be asked about, and of any that is not certainly gone
  # (`presence/1`).
  defp put_right_missing(%Workspace{} = workspace) do
    with :gone <- presence(workspace),
         :ok <- forget_worktree(workspace, :gone),
         {:removed, workspace} <- mark_gone(workspace) do
      note_removal(workspace, "missing")
      {:ok, workspace}
    else
      :there -> {:error, still_there(workspace)}
      {:kept, reason} -> {:error, reason}
      {:error, _reason} = error -> error
    end
  end

  # Whether the workspace's files are there, which every path that marks
  # one removed asks: `:there`, `:gone`, or an error when nobody can tell.
  # It is gone only when the folder it was in is there, as it is not when
  # its disk is not mounted, and nothing is at its path, a link that leads
  # nowhere included. A task's own repository may also wait to be put back.
  defp presence(%Workspace{path: path} = workspace) do
    with :ok <- if(workspace.copy, do: Copy.put_back(path), else: :ok) do
      case {File.stat(Path.dirname(path)), File.lstat(path)} do
        {_folder, {:ok, _}} ->
          :there

        {{:ok, _}, {:error, :enoent}} ->
          :gone

        {{:error, :enoent}, _} ->
          {:error,
           {:git,
            "the folder that holds it, #{Path.dirname(path)}, is not there, so its files may " <>
              "be on a disk that is not mounted. If they are gone for good, make that folder again"}}

        {_folder, {:error, reason}} ->
          {:error, {:git, "the server could not look at #{path}: #{:file.format_error(reason)}"}}
      end
    end
  end

  # Marks the workspace removed if it is gone, looked at just before.
  defp mark_gone(workspace) do
    case presence(workspace) do
      :gone -> mark_removed(workspace)
      :there -> {:kept, still_there(workspace)}
      {:error, reason} -> {:kept, reason}
    end
  end

  defp still_there(%Workspace{path: path}) do
    if File.dir?(path),
      do: :workspace_changed,
      else: {:git, "what is at #{path} is not a folder"}
  end

  # Removes a worktree and git's record of it, and checks that git has let
  # go of its branch. One that was `:gone` when `presence/1` looked loses
  # only the record, so its files are safe if they come back meanwhile.
  defp forget_worktree(%Workspace{type: "repo", copy: false} = workspace, looked) do
    %{repo: repo, path: path, branch: branch} = workspace
    remove = if looked == :gone, do: &Git.forget_worktree/2, else: &Git.remove_worktree/2

    with {:ok, source} <- source(repo),
         :ok <- remove.(source, path),
         false <- Git.worktree_registered?(source, path) do
      :ok
    else
      {:error, :there} -> {:error, still_there(workspace)}
      held when held in [true, {:error, :locked}] -> {:error, {:worktree_held, path, branch}}
      {:error, _reason} = error -> error
    end
  end

  defp forget_worktree(_workspace, _looked), do: :ok

  @doc """
  Runs `fun` under the workspace's lock and returns what it returns. The
  lock is the one every removal, promotion and new task in the workspace
  takes (`release/1`, `promote/2`, `occupy/2`), and archiving or
  unarchiving one of its sessions too (`Joseph.Sessions.Cleanup.holding/2`).
  A process that holds it can take it again.
  """
  def lock(%Workspace{} = workspace, fun) when is_function(fun, 0), do: locked(workspace, fun)

  # One lock for each workspace, for whatever reads who holds it, takes
  # it, moves it or removes it. It is taken again freely by the process
  # that holds it, since `:global` would let it go at the inner exit.
  defp locked(%Workspace{id: id} = workspace, fun) do
    key = {__MODULE__, :locked, id}

    if Process.get(key) do
      fun.()
    else
      :global.trans(
        {{__MODULE__, id}, self()},
        fn ->
          Process.put(key, true)

          try do
            # A server that stopped in the middle of a removal.
            if workspace.copy, do: Copy.put_back(workspace.path)
            fun.()
          after
            Process.delete(key)
          end
        end,
        [node()]
      )
    end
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
        case remove_expired(workspace, now) do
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
          where: w.type == "repo" and is_nil(w.removed_at) and is_nil(w.promoted_at),
          where: is_nil(w.lane) or w.lane != "direct"
      )

    for workspace <- worktrees,
        ever_used?(workspace),
        {:removed, workspace} <- [release(workspace)] do
      note_removal(workspace, "retried")
      workspace
    end
  end

  @doc """
  Marks removed every scratch area and task branch's worktree whose
  directory has gone without its row saying so, and returns them. A
  directory can go behind the server's back: an agent that runs
  `git worktree remove` to take a branch into another worktree, a person
  tidying up, or a server stopped half way through a removal. Until the
  row says so it is listed as live, and a restore from a backup finds
  rows that point at nothing. A workspace that a session still open is
  working in is left to that session.

  Each one is put right under its lock, as `occupy/2` does: git's record
  of a worktree is pruned and the sessions that used it are told. One
  that is not certainly gone is left alone and the reason is logged, as
  for a directory whose parent is missing too, since the disk that holds
  it may only be unmounted. So is a worktree that git still holds after
  the prune. The `Joseph.Workspaces.Sweeper` runs this
  a minute after the server starts and with every sweep after that.
  """
  def sweep_missing do
    closed = Session.closed_statuses()

    candidates =
      Repo.all(
        from w in Workspace,
          as: :workspace,
          where: w.type in ["scratch", "repo"] and is_nil(w.removed_at),
          where: not is_nil(w.path),
          where: is_nil(w.lane) or w.lane != "direct",
          where:
            not exists(
              from s in Session,
                where: s.workspace_id == parent_as(:workspace).id and s.status not in ^closed
            ),
          order_by: [w.inserted_at, w.id]
      )

    answers =
      for workspace <- candidates, missing?(workspace), do: put_right_if_missing(workspace)

    # Once for each reason: a disk that is not mounted can hold hundreds.
    for reason <- Enum.uniq(for {:error, reason} <- answers, do: reason) do
      Logger.warning("A missing workspace was not marked removed: #{reason_text(reason)}")
    end

    for {:ok, workspace} <- answers, do: workspace
  end

  defp reason_text({:git, reason}), do: reason
  defp reason_text(reason), do: explain(reason) || inspect(reason)

  defp put_right_if_missing(workspace) do
    locked(workspace, fn ->
      case get(workspace.id) do
        %Workspace{removed_at: nil} = current ->
          if missing?(current), do: put_right_missing(current), else: :present

        _removed ->
          :already_removed
      end
    end)
  end

  defp ever_used?(workspace) do
    Repo.exists?(from s in Session, where: s.workspace_id == ^workspace.id)
  end

  # Looked at again under the lock: the area may have been promoted since.
  defp remove_expired(workspace, now) do
    locked(workspace, fn ->
      case get(workspace.id) do
        %Workspace{type: "scratch", removed_at: nil} = workspace ->
          if expired?(workspace, now), do: remove(workspace), else: {:kept, :in_use}

        _other ->
          {:kept, :already_removed}
      end
    end)
  end

  defp expired?(%Workspace{ttl: nil}, _now), do: false

  defp expired?(%Workspace{} = workspace, now) do
    sessions = Repo.all(from s in Session, where: s.workspace_id == ^workspace.id)

    # An archived session keeps its files for the grace period, which the
    # scratch area's own time does not cut short, and any session keeps
    # them while an artefact is still to be copied from them.
    if Enum.all?(sessions, &(Session.closed?(&1) and not keeping?(&1))) and
         not awaiting_artefacts?(workspace) do
      last_used =
        sessions
        |> Enum.map(& &1.updated_at)
        |> Enum.max(DateTime, fn -> workspace.inserted_at end)

      DateTime.diff(now, last_used) > workspace.ttl
    else
      false
    end
  end

  defp keeping?(%Session{status: "archived", cleaned_up_at: nil}), do: true
  defp keeping?(_session), do: false

  defp awaiting_artefacts?(workspace) do
    Repo.exists?(
      from s in Session,
        where: s.workspace_id == ^workspace.id,
        where: s.id in subquery(Joseph.Tasks.Endings.awaiting_artefacts())
    )
  end

  defp note_removal(workspace, reason),
    do: note(workspace, "workspace_removed", %{reason: reason})

  # Writes an event about the workspace to the log of each session that
  # used it.
  defp note(workspace, type, payload) do
    for id <- Repo.all(from s in Session, where: s.workspace_id == ^workspace.id, select: s.id) do
      Sessions.append_event(id, %{
        type: type,
        sender: "server",
        payload: Map.merge(%{workspace_id: workspace.id, path: workspace.path}, payload)
      })
    end
  end

  defp remove(%Workspace{type: "scratch", path: path} = workspace) do
    case File.rm_rf(path) do
      {:ok, _} -> mark_gone(workspace)
      {:error, reason, file} -> {:kept, {:file, file, reason}}
    end
  end

  # A task's own repository goes only when it is known to hold nothing that
  # is not elsewhere (`Copy.settled/3`), and stays in any other case. It
  # stays too when the listed checkout's branch has parted from the task's,
  # so that the user finds both sides.
  defp remove(%Workspace{type: "repo", copy: true, path: path} = workspace) do
    settled = fn source, path ->
      with {:ok, id} <- Copy.settled(source, path, workspace.branch),
           :ok <- Copy.record(source, path, workspace.branch, id),
           do: {:ok, id}
    end

    # The folder of all of them is asked for first: without it, as on a disk
    # that is not there, a repository that cannot be found is not gone.
    with :ok <- placed(workspace),
         :there <- presence(workspace),
         {:ok, source} <- source(workspace.repo),
         :ok <- Copy.delete(path, &settled.(source, &1)) do
      mark_gone(workspace)
    else
      :gone -> mark_gone(workspace)
      {:kept, _reason} = kept -> kept
      {:error, reason} -> {:kept, reason}
    end
  end

  defp remove(%Workspace{type: "repo"} = workspace) do
    with looked when looked in [:there, :gone] <- presence(workspace),
         :ok <- forget_worktree(workspace, looked) do
      mark_gone(workspace)
    else
      {:error, reason} -> {:kept, reason}
    end
  end

  # A workspace of type `none` has nothing on disk.
  defp remove(%Workspace{type: "none"} = workspace), do: mark_removed(workspace)

  defp remove(%Workspace{}), do: {:kept, :not_removable}

  # A repository somewhere the server does not put them now was made by
  # another version or under another setting. It is left alone.
  defp placed(%Workspace{copy: true, path: path}) do
    if Copy.placed?(path), do: :ok, else: {:error, {:copy_outside, path}}
  end

  defp mark_removed(workspace) do
    {:removed,
     workspace |> Ecto.Changeset.change(removed_at: DateTime.utc_now()) |> Repo.update!()}
  end

  @doc """
  The folder that holds the task worktrees of the repository called
  `repo`: `<workspaces>/<repo>/worktrees`.
  """
  def worktrees_dir(repo), do: Path.join([Paths.get(:workspaces), repo, "worktrees"])

  defp add_worktree(source, repo, branch) do
    id = Ecto.UUID.generate()
    # The ID keeps apart two branches whose names differ only in a slash.
    name = String.replace(branch, "/", "-") <> "-" <> String.slice(id, 0, 8)
    path = Path.join(worktrees_dir(repo), name)

    {base, default, fetched} = base(source)

    with :ok <- not_default(repo, branch, default, fetched),
         :ok <- not_lost(Path.dirname(path)),
         :ok <- make_dir(Path.dirname(path)),
         :ok <- Git.add_worktree(source, path, branch, base),
         {:ok, workspace} <-
           insert_worktree(source, %Workspace{
             id: id,
             type: "repo",
             path: path,
             repo: repo,
             branch: branch
           }) do
      case fetched do
        :ok -> {:ok, workspace}
        {:refused, reason} -> {:ok, %{workspace | fetch_refused: reason}}
        {:failed, reason} -> {:ok, %{workspace | fetch_failed: reason}}
      end
    end
  end

  # A repository of the task's own for `branch`, in the place and under
  # the name a worktree would have, for a task that runs in the sandbox
  # (`Joseph.Workspaces.Copy`). The listed checkout may not have the
  # branch checked out, in itself or in a worktree: git would then refuse
  # to take the task's commits into it.
  defp add_copy(source, repo, branch) do
    id = Ecto.UUID.generate()
    name = String.replace(branch, "/", "-") <> "-" <> String.slice(id, 0, 8)
    path = Path.join([Copy.root(), repo, name])

    # The folder is the server's before git looks at the remote, so that it
    # is hidden from it, and nothing is made before it is known to be free.
    with :ok <- apart(source, repo),
         :ok <- not_lost(Path.dirname(path)),
         :ok <- Copy.claim(),
         :ok <- make_dir(Path.dirname(path)),
         {base, default, fetched} = seen_base(source),
         :ok <- observed(source, repo, fetched),
         :ok <- not_default(repo, branch, default, fetched),
         :ok <- not_checked_out(source, repo, branch),
         :ok <- copied(Copy.create(source, path, branch, base), repo, branch, fetched),
         {:ok, workspace} <-
           insert_worktree(source, %Workspace{
             id: id,
             type: "repo",
             path: path,
             repo: repo,
             branch: branch,
             copy: true
           }) do
      case fetched do
        :ok -> {:ok, workspace}
        {:refused, reason} -> {:ok, %{workspace | fetch_refused: reason}}
        {:failed, reason} -> {:ok, %{workspace | fetch_failed: reason}}
      end
    end
  end

  # A task gets what the server has seen of the remote, and until it has
  # seen it once there is nothing to give.
  defp observed(source, repo, fetched) do
    remote = Git.remote(source)

    if remote == nil or Git.observed?(source, remote),
      do: :ok,
      else: {:error, {:never_seen, repo, if(is_tuple(fetched), do: elem(fetched, 1))}}
  end

  defp copied({:error, :no_base}, repo, branch, fetched) do
    reason = if is_tuple(fetched), do: elem(fetched, 1)
    {:error, {:no_base, repo, branch, reason}}
  end

  defp copied(result, _repo, _branch, _fetched), do: result

  # The folder of the tasks' repositories and the places the server's git
  # works in are never one inside the other, or git would have both in
  # view: every listed checkout with its git folders, and this one's
  # remote when it is on this machine.
  defp apart(source, repo) do
    root = Dirs.real(Copy.root())
    listed = for name <- Map.keys(Application.get_env(:joseph, :repos, %{})), do: repo_path(name)

    places =
      Enum.flat_map(Enum.uniq([source | listed]), &places/1) ++
        case Git.remote(source) do
          nil -> []
          remote -> local(Git.remote_url(source, remote), source)
        end

    if Enum.any?(places, &(inside?(&1, root) or inside?(root, &1))),
      do: {:error, {:copies_overlap, repo, Copy.root()}},
      else: :ok
  end

  defp places(path) when is_binary(path) do
    case Dirs.find(path) do
      {:ok, dirs} ->
        for place <- [path, dirs.git_dir, dirs.common_dir | Git.Call.borrowed(dirs)],
            do: Dirs.real(place)

      {:error, _} ->
        [Dirs.real(path)]
    end
  end

  defp places(_no_path), do: []

  defp local(url, source) when is_binary(url) do
    if Hosts.host(url) == :local,
      do: [url |> Hosts.folder(source) |> Dirs.real()],
      else: []
  end

  defp local(_no_url, _source), do: []

  defp inside?(path, folder), do: path == folder or String.starts_with?(path, folder <> "/")

  defp not_checked_out(source, repo, branch) do
    case Git.worktrees(source) do
      {:ok, worktrees} ->
        if Enum.any?(worktrees, &(&1.branch == branch and not &1.prunable)),
          do: {:error, {:branch_checked_out, repo, branch}},
          else: :ok

      {:error, _reason} = error ->
        error
    end
  end

  # The workspace for `branch`: the one kept for it, or a new one, which
  # is a repository of the task's own when `copy?` and a worktree
  # otherwise. The default branch is the direct lane's and never a task
  # branch's, whether the workspace is new or kept.
  #
  # One kept in the other form, from before the sandbox was turned on or
  # off for the repository, is removed as an archive would remove it, and
  # the branch then gets a new one. It stays, and the task does not
  # start, while a task uses it or it holds work that is not saved.
  defp branch_worktree(source, repo, branch, copy?, tries) do
    case live_worktree(repo, branch) do
      nil ->
        if copy?, do: add_copy(source, repo, branch), else: add_worktree(source, repo, branch)

      %Workspace{copy: kept} = workspace when kept != copy? ->
        looked = locked(workspace, fn -> presence(workspace) end)

        case with(at when at in [:there, :gone] <- looked, do: release(workspace)) do
          {:removed, _workspace} when tries > 1 ->
            branch_worktree(source, repo, branch, copy?, tries - 1)

          {:kept, :already_removed} when tries > 1 ->
            branch_worktree(source, repo, branch, copy?, tries - 1)

          {:error, _reason} = error ->
            error

          {:kept, {:git, _output} = reason} ->
            if unsaved_work?(workspace),
              do: {:error, {:workspace_form, repo, branch, copy?}},
              else: {:error, reason}

          # These have a reason of their own, whichever form was asked for.
          {:kept, reason} when reason not in [:in_use, :already_removed] ->
            {:error, reason}

          _kept ->
            {:error, {:workspace_form, repo, branch, copy?}}
        end

      workspace ->
        with :ok <- not_default(repo, branch, lane_default(source)) do
          case reuse_worktree(source, workspace, branch) do
            :again when tries > 1 -> branch_worktree(source, repo, branch, copy?, tries - 1)
            :again -> {:error, {:workspace_exists, repo, branch}}
            result -> result
          end
        end
    end
  end

  # Whether work that is not saved, by name, is why `release/1` kept it.
  defp unsaved_work?(%Workspace{copy: true} = workspace) do
    with {:ok, %{lost: lost}} <- would_lose(workspace),
         do: Enum.any?(lost, fn {_what, names} -> names != [] end),
         else: (_kept -> false)
  end

  defp unsaved_work?(workspace),
    do: match?({:ok, %{uncommitted: [_ | _]}}, unsaved(workspace))

  # A worktree kept for its branch is looked at under its lock, as it is
  # now. It may have another branch checked out by then, because the task
  # that worked there switched: the row is put right, under the branch the
  # worktree has, and the branch asked for gets a worktree of its own
  # (`:again` looks it up again). A task that already holds the worktree
  # keeps the branch it asked for (`task_branch/1`), so its check before it
  # starts still finds it moved. A worktree with no branch checked out, or
  # with the default branch, cannot be put right so, and is not used. One
  # whose directory has gone without its row saying so is put right and
  # replaced, and one changed by another request since it was looked up is
  # looked up again.
  defp reuse_worktree(source, workspace, branch) do
    locked(workspace, fn ->
      case get(workspace.id) do
        %Workspace{removed_at: nil, branch: ^branch} = workspace ->
          case worktree_branch(workspace) do
            :ok ->
              {:ok, workspace}

            {:error, {:worktree_missing, _path, _branch}} ->
              with {:ok, _workspace} <- put_right_missing(workspace), do: :again

            {:error, {:worktree_branch, _path, _branch, nil}} = error ->
              error

            {:error, {:copy_outside, _path}} = error ->
              error

            # A task's own repository belongs to its branch, which is what
            # the server takes from it: its row is never given another.
            {:error, {:worktree_branch, _path, _branch, _current}} = error
            when workspace.copy ->
              error

            {:error, {:worktree_branch, path, _branch, current}} ->
              case lane_default(source) do
                :unknown -> {:error, {:default_unknown, workspace.repo}}
                ^current -> {:error, {:worktree_default, path, branch, current}}
                _other -> relabel(workspace, current)
              end
          end

        _changed ->
          :again
      end
    end)
  end

  defp relabel(workspace, current) do
    workspace
    |> Ecto.Changeset.change(branch: current)
    |> Ecto.Changeset.unique_constraint([:repo, :branch])
    |> Repo.update()
    |> case do
      {:ok, _workspace} -> :again
      {:error, _changeset} -> {:error, {:workspace_exists, workspace.repo, current}}
    end
  end

  @doc """
  Whether a task branch's worktree is there and has `branch` checked out:
  the branch the task asked for, or failing that the one the workspace's
  row names. Returns `:ok`, `{:error, {:worktree_missing, path, branch}}`
  when its directory is gone, or `{:error, {:worktree_branch, path, branch,
  current}}` with the branch the worktree has instead (`nil` for none).
  Any other workspace is `:ok`.
  """
  def worktree_branch(workspace, branch \\ nil)

  def worktree_branch(%Workspace{type: "repo", lane: lane} = workspace, branch)
      when lane != "direct" do
    case branch || workspace.branch do
      nil ->
        :ok

      branch when workspace.copy and workspace.removed_at == nil ->
        with :ok <- placed(workspace), do: checked_out(workspace, branch)

      branch ->
        checked_out(workspace, branch)
    end
  end

  def worktree_branch(_workspace, _branch), do: :ok

  defp checked_out(%Workspace{path: path} = workspace, branch) do
    if workspace.removed_at == nil and File.dir?(path) do
      current =
        if workspace.copy, do: Copy.current_branch(path), else: Git.current_branch(path)

      case current do
        ^branch -> :ok
        current -> {:error, {:worktree_branch, path, branch, current}}
      end
    else
      {:error, {:worktree_missing, path, branch}}
    end
  end

  # What a new task branch is cut from, the remote's default branch, and
  # how the fetch went, as `Git.fetch_or_refused/2` gives it: `{ref,
  # default, fetched}`. The ref is the remote's default branch as a fetch has just
  # left it. The listed checkout's own copy of the branch can be far
  # behind, and a task that starts from it works on old files. A fetch that
  # fails or that the server refuses is not an error, since the machine may
  # be offline: the branch is then cut from what was last seen of the
  # remote, and the reason goes to `start_task`'s result and the task's
  # brief. A remote that could not be reached is not asked for its
  # default branch either. The ref is `nil` for a repository with no
  # remote, one whose default branch cannot be found, and one whose
  # fetch does not bring that branch (a clone of a single other branch),
  # where the checkout's current commit has to do. The default branch is
  # known even then, from the checkout or the remote, so that no task
  # branch can be it; `nil` only with no remote, or none that says.
  defp base(source),
    do: base(source, &Git.fetch_or_refused/2, &["refs/remotes/#{&1}/"])

  # The same for a sandboxed task, from the server's own look at the
  # remote and nothing else.
  defp seen_base(source),
    do: base(source, &Git.look/2, &[Git.Call.seen(&1) <> "heads/"])

  defp base(source, fetch, places) do
    case Git.remote(source) do
      remote when is_binary(remote) ->
        fetched = fetch.(source, remote)

        case Git.default_branch(source, remote, ask: not Git.unreachable?(fetched)) do
          branch when is_binary(branch) ->
            refs = for place <- places.(remote), do: place <> branch
            {Enum.find(refs, &Git.ref_exists?(source, &1)), branch, fetched}

          nil ->
            {nil, :unknown, fetched}
        end

      nil ->
        {nil, nil, :ok}
    end
  end

  # The default branch is the direct lane's. A worktree on it would let a
  # task push to it under the branch lane's rules.
  #
  # A repository with a remote whose default branch cannot be found, as
  # when the server would not fetch from it and the checkout has no
  # `refs/remotes/<remote>/HEAD`, gets no task branch at all: the branch
  # asked for might be the default. Why it was not fetched from is said too.
  defp not_default(repo, branch, default, fetched) do
    case {not_default(repo, branch, default), fetched} do
      {{:error, {:default_unknown, repo}}, {_refused_or_failed, reason}} ->
        {:error, {:default_unknown, repo, reason}}

      {result, _fetched} ->
        result
    end
  end

  defp not_default(repo, _branch, :unknown), do: {:error, {:default_unknown, repo}}
  defp not_default(repo, branch, branch), do: {:error, {:default_branch, repo, branch}}
  defp not_default(_repo, _branch, _default), do: :ok

  # The remote's default branch for the branch lane's check: `nil` for a
  # repository with no remote, and `:unknown` when there is a remote and
  # its default cannot be found.
  defp lane_default(source) do
    case Git.remote(source) do
      nil -> nil
      remote -> Git.default_branch(source, remote) || :unknown
    end
  end

  # The remote's default branch, with no fetch: as the listed checkout
  # knows it, or as the remote says when the checkout does not know. `nil`
  # for a repository with no remote.
  defp default_branch(source) do
    with remote when is_binary(remote) <- Git.remote(source),
         do: Git.default_branch(source, remote)
  end

  @doc """
  The lane a task would get in the `repo` workspace that `spec` describes,
  as the repository's git mode stands now: `{:ok, "branch" | "direct"}`,
  or the error `create/2` would give, which `explain/1` puts into words.
  Nothing is made. `opts[:git_mode]` is as for `create/2`.
  """
  def check_lane(%{type: "repo", repo: repo} = spec, opts \\ []) when is_binary(repo) do
    if repo_path(repo),
      do: lane(repo, spec[:lane], spec[:branch], opts[:git_mode]),
      else: {:error, {:unknown_repo, repo}}
  end

  # Which lane a request gets, as the repository's git mode has it.
  defp lane(repo, asked, branch, default_mode) do
    mode = repo_mode(repo, default_mode)

    cond do
      asked not in [nil, "branch", "direct"] -> {:error, {:invalid_lane, asked}}
      asked == "direct" and mode == "branch" -> {:error, {:lane_closed, repo, "direct", mode}}
      asked == "direct" and branch != nil -> {:error, :branch_on_direct_lane}
      asked == "direct" -> {:ok, "direct"}
      mode != "direct" -> {:ok, "branch"}
      asked == "branch" or branch != nil -> {:error, {:lane_closed, repo, "branch", mode}}
      true -> {:ok, "direct"}
    end
  end

  # The direct lane's workspace for a repository: the one there is, or a
  # new one, whose path is the listed checkout. A row made before that,
  # which points at a clone of Joseph's, is pointed at the listed checkout
  # by `prepare/1`.
  defp direct(source, repo) do
    cond do
      workspace = live_direct(repo) ->
        {:ok, workspace}

      Git.remote(source) == nil ->
        {:error, {:no_remote, repo}}

      true ->
        %Workspace{type: "repo", repo: repo, lane: "direct", path: source}
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.unique_constraint(:repo)
        |> Repo.insert()
        |> case do
          {:ok, workspace} -> {:ok, workspace}
          # Another caller made it at the same moment.
          {:error, _changeset} -> {:ok, live_direct(repo)}
        end
    end
  end

  @doc "The direct lane's workspace for the repository called `repo`, or `nil`."
  def live_direct(repo) do
    Repo.one(
      from w in Workspace,
        where:
          w.type == "repo" and w.repo == ^repo and w.lane == "direct" and is_nil(w.removed_at)
    )
  end

  @doc "Whether `prepare/1` has work to do before an agent starts in the workspace."
  def needs_preparing?(%Workspace{type: "repo", lane: "direct", removed_at: nil}), do: true
  def needs_preparing?(_workspace), do: false

  @doc """
  Gets the direct lane's checkout, the listed checkout itself, ready for a
  task: checks it, fetches, and moves the default branch forward to where
  the remote has it. Returns `{:ok, branch}` with the default branch's
  name. The remote is the checkout's own (`Git.remote/1`), whatever it is
  called, and a repository with none is `{:error, {:no_remote, repo}}`.

  It only ever moves forward. The checkout has to be as a finished task
  leaves it: on the default branch, with nothing that is not committed and
  no commit the remote lacks. Anything else may be the only copy of
  someone's work, an earlier task's or the user's, so nothing is touched
  and the answer is `{:error, {:direct_checkout, path, problem}}`, where
  `problem` is:

    * `{:uncommitted, files}`
    * `{:off_branch, current, branch}`, with `current` `nil` when no
      branch is checked out
    * `{:unpushed, count, branch}`: commits the remote does not have,
      whether or not the remote has moved on as well

  The checks come in that order: the branch and what is not committed
  before the fetch, the commits the remote lacks after it, then the
  fast-forward. A fetch that fails, or that the server refuses, is
  `{:error, {:direct_fetch, path, reason}}`, with the reason in the
  server's own words. A fast-forward that fails is
  `{:error, {:direct_sync, path, output}}`.

  A row made before the direct lane used the listed checkout points at a
  clone of Joseph's: it is pointed at the listed checkout first
  (`repoint_direct/2`), or the old clone's problem is the answer.

  The commands talk to the remote, so this can take a while: do not call
  it from a process that others wait on.
  """
  def prepare(%Workspace{type: "repo", lane: "direct", repo: repo} = workspace) do
    with {:ok, source} <- source(repo),
         {:ok, remote} <- direct_remote(repo, source),
         {:ok, path} <- direct_path(workspace),
         {:ok, branch} <- direct_branch(repo, path, remote),
         :ok <- as_left(path, branch),
         :ok <- fetched(path, Git.fetch_or_refused(path, remote)),
         :ok <- nothing_unpushed(path, [branch], remote, branch),
         :ok <- sync(path, Git.fast_forward(path, "refs/remotes/#{remote}/#{branch}")) do
      {:ok, branch}
    end
  end

  @doc """
  Points a direct-lane row made before the direct lane used the listed
  checkout, whose path is Joseph's old clone at `<workspaces>/<repo>/direct`,
  at the listed checkout.

  Returns `{:ok, workspace}` as it is now when there is nothing to do: the
  row already points at the listed checkout, or is no direct-lane row.
  Returns `{:moved, old_path, workspace}` once the row points at the
  listed checkout, and the sessions that used the row are told where it
  went (`workspace_moved`).

  The old clone must be as a finished task leaves it: on the default
  branch, with nothing that is not committed and nothing that its remote
  lacks, as it last saw the remote; or it must be gone, or an empty
  folder. Otherwise the answer is `{:error, {:direct_checkout, old_path,
  problem}}`, as `prepare/1` gives it, and the row stays, so that work
  there is not stranded. The old clone's folder is never removed: that is
  left to a person.

  Options:

    * `dry_run: true` changes nothing: `{:moved, old_path, workspace}`
      then says what would be done.
    * `idle_only: true` refuses with `{:error, :workspace_in_use}` while a
      session is at work in the row (`active_session/1`), whose agent
      would still be in the old clone. `prepare/1` does not pass it, since
      the session it prepares is the one at work.

  Runs under the workspace's lock.
  """
  def repoint_direct(workspace, opts \\ [])

  def repoint_direct(%Workspace{type: "repo", lane: "direct"} = workspace, opts) do
    with {:ok, source} <- source(workspace.repo) do
      result =
        locked(workspace, fn ->
          case get(workspace.id) do
            %Workspace{removed_at: nil, path: old} = current ->
              cond do
                same_path?(old, source) ->
                  {:ok, current}

                opts[:idle_only] && active_session(current) != nil ->
                  {:error, :workspace_in_use}

                true ->
                  with :ok <- old_clone_left(old, current.branch || default_branch(source)) do
                    moved = %{current | path: source}

                    if opts[:dry_run],
                      do: {:would_move, old, moved},
                      else:
                        {:moved, old, Repo.update!(Ecto.Changeset.change(current, path: source))}
                  end
              end

            _removed ->
              {:error, :workspace_removed}
          end
        end)

      # The logs are written after the lock has gone, so that no session
      # process is called while it is held.
      case result do
        {:moved, old, moved} ->
          note_moved(moved, old, "direct_lane")
          {:moved, old, moved}

        {:would_move, old, moved} ->
          {:moved, old, moved}

        other ->
          other
      end
    end
  end

  def repoint_direct(%Workspace{} = workspace, _opts), do: {:ok, workspace}

  @doc """
  Writes a `workspace_moved` event, from `from` to the workspace's path
  now, to the log of each session that used it, so that a session's log
  says where its files went. Call it without the workspace's lock held.
  """
  def note_moved(%Workspace{} = workspace, from, reason),
    do: note(workspace, "workspace_moved", %{from: from, to: workspace.path, reason: reason})

  @doc """
  The name of the remote that a direct-lane task pushes to: the
  checkout's own (`Git.remote/1`), or `origin` when it cannot be read.
  """
  def remote_name(%Workspace{path: path}) when is_binary(path) do
    (File.dir?(path) && Git.remote(path)) || "origin"
  end

  def remote_name(_workspace), do: "origin"

  @doc "Whether two paths name the same place, once expanded."
  def same_path?(a, b) when is_binary(a) and is_binary(b), do: Path.expand(a) == Path.expand(b)
  def same_path?(_a, _b), do: false

  # Joseph's old clone for the direct lane, as `repoint_direct/2` needs it
  # to be before the row leaves it.
  defp old_clone_left(path, branch) do
    cond do
      not File.dir?(path) ->
        :ok

      File.ls(path) == {:ok, []} ->
        :ok

      not File.exists?(Path.join(path, ".git")) ->
        {:error, {:direct_sync, path, "it is not a git checkout"}}

      true ->
        case branch || Git.current_branch(path) do
          nil ->
            {:error, {:direct_checkout, path, {:off_branch, nil, "the default branch"}}}

          branch ->
            with :ok <- as_left(path, branch),
                 do: nothing_unpushed(path, ["refs/heads/" <> branch], Git.remote(path), branch)
        end
    end
  end

  defp direct_path(workspace) do
    case repoint_direct(workspace) do
      {:ok, %Workspace{path: path}} -> {:ok, path}
      {:moved, _old, %Workspace{path: path}} -> {:ok, path}
      {:error, reason} -> {:error, reason}
    end
  end

  defp direct_remote(repo, source) do
    case Git.remote(source) do
      nil -> {:error, {:no_remote, repo}}
      remote -> {:ok, remote}
    end
  end

  @doc """
  Records the default branch that `prepare/1` found for the direct lane's
  workspace. Returns `{:ok, workspace}`, or
  `{:error, {:branch_in_use, repo, branch}}` when a task's worktree has
  that branch, which can only be one made before the branch was known to
  be the default.
  """
  def set_branch(%Workspace{branch: branch} = workspace, branch), do: {:ok, workspace}

  def set_branch(%Workspace{} = workspace, branch) do
    workspace
    |> Ecto.Changeset.change(branch: branch)
    |> Ecto.Changeset.unique_constraint([:repo, :branch])
    |> Repo.update()
    |> case do
      {:ok, workspace} -> {:ok, workspace}
      {:error, _changeset} -> {:error, {:branch_in_use, workspace.repo, branch}}
    end
  end

  defp fetched(_path, :ok), do: :ok
  defp fetched(path, {_refused_or_failed, reason}), do: {:error, {:direct_fetch, path, reason}}

  defp sync(_path, :ok), do: :ok
  defp sync(path, {:error, {:git, output}}), do: {:error, {:direct_sync, path, output}}

  defp direct_branch(repo, path, remote) do
    case Git.default_branch(path, remote) do
      nil -> {:error, {:no_default_branch, repo}}
      branch -> {:ok, branch}
    end
  end

  defp as_left(path, branch) do
    current = Git.current_branch(path)

    case Git.uncommitted(path) do
      {:ok, []} when current == branch -> :ok
      {:ok, []} -> {:error, {:direct_checkout, path, {:off_branch, current, branch}}}
      {:ok, files} -> {:error, {:direct_checkout, path, {:uncommitted, files}}}
      {:error, {:git, output}} -> {:error, {:direct_sync, path, output}}
    end
  end

  defp nothing_unpushed(path, revs, remote, branch) do
    case Git.lacking(path, revs, remote, branch) do
      {:ok, 0} -> :ok
      {:ok, count} -> {:error, {:direct_checkout, path, {:unpushed, count, branch}}}
      {:error, {:git, output}} -> {:error, {:direct_sync, path, output}}
    end
  end

  @doc """
  A refusal from `create/2` or `prepare/1` in words, for whoever asked for
  the task. `nil` for a reason that is not about lanes.
  """
  def explain({:invalid_lane, lane}),
    do: "lane must be branch or direct, not #{inspect(lane)}"

  def explain({:lane_closed, repo, "direct", mode}),
    do:
      "the repository #{repo} is in git mode #{mode}, which keeps tasks off its default " <>
        "branch: every task there gets a branch of its own. Nothing was started. Leave " <>
        "out lane to give the task a branch, or tell the user that the repository's " <>
        "mode would have to be mixed or direct"

  def explain({:lane_closed, repo, _lane, mode}),
    do:
      "the repository #{repo} is in git mode #{mode}: every task there works on its " <>
        "default branch, one at a time, and there are no task branches. Nothing was " <>
        "started. Leave out lane and branch, or tell the user that the repository's " <>
        "mode would have to be mixed or branch"

  def explain(:branch_on_direct_lane),
    do:
      "the direct lane works on the repository's default branch, so it takes no branch. " <>
        "Leave out branch, or leave out lane to work on a branch"

  def explain({:no_remote, repo}),
    do:
      "the repository #{repo} has no remote, and the direct lane works by fetching from " <>
        "one and pushing to it"

  def explain({:no_default_branch, repo}),
    do: "the remote of the repository #{repo} does not say which branch is its default"

  def explain({:default_unknown, repo}),
    do:
      "the server cannot tell which branch is the default of #{repo}'s remote, so it gives " <>
        "no task a branch there, since the branch might be that one. Running " <>
        "git remote set-head <remote> --auto in the listed checkout records it, or the " <>
        "remote's host may need adding to the server's git hosts"

  def explain({:default_unknown, repo, reason}),
    do:
      explain({:default_unknown, repo}) <>
        ". The server did not fetch from the remote just now, because #{reason}"

  def explain({:default_branch, repo, branch}),
    do:
      "#{branch} is the default branch of #{repo}, and a task branch cannot be that. " <>
        "Give another branch, or ask for lane direct to work on #{branch} itself"

  def explain({:worktree_branch, path, branch, nil}),
    do:
      "the worktree for #{branch} at #{path} has no branch checked out any more, so the " <>
        "task was not started there. Ask the user what to do with it, or give the task " <>
        "another branch"

  def explain({:worktree_branch, path, branch, current}),
    do:
      "the worktree for #{branch} at #{path} has #{current} checked out now, so the task " <>
        "was not started there. Start it again to get a worktree of its own on #{branch}"

  def explain({:unknown_repo, name}), do: "no repository called #{name} is configured"
  def explain({:not_a_repository, path}), do: "#{path} is not a git repository"

  def explain(:workspace_changed),
    do: "the workspace changed while the server looked at it. Try again"

  def explain({:worktree_held, path, branch}),
    do:
      "the worktree for #{branch} at #{path} is not there, but git still holds the branch " <>
        "for it, perhaps because the worktree is locked, so no new worktree can have that " <>
        "branch. Ask the user to bring it back, or to unlock and prune it with git worktree"

  def explain({:folder_missing, folder}),
    do:
      "the folder #{folder} is not there, and other tasks have workspaces in it. It may be " <>
        "on a disk that is not mounted, so the server did not make it again. Ask the user to " <>
        "bring the folder back or, if it is gone for good, to make it again, empty"

  def explain({:worktree_missing, path, branch}),
    do:
      "the worktree for #{branch} at #{path} is no longer there, so the task was not " <>
        "started. Start it again to get a new worktree on #{branch}"

  def explain({:worktree_default, path, branch, current}),
    do:
      "the worktree for #{branch} at #{path} has #{current}, the repository's default " <>
        "branch, checked out now, and a task branch cannot be that, so the task was not " <>
        "started there. Ask the user to switch that worktree back to #{branch} or remove " <>
        "it, or give the task another branch"

  def explain({:workspace_form, repo, branch, true}),
    do:
      "the branch #{branch} of #{repo} has a worktree from a task that ran outside the " <>
        "sandbox, which a task still uses or which holds work that is not saved, and a " <>
        "task in the sandbox needs a repository of its own. Finish and archive that task " <>
        "first, or give this one another branch"

  def explain({:workspace_form, repo, branch, false}),
    do:
      "the branch #{branch} of #{repo} has a sandboxed task's own repository, which a " <>
        "task still uses or which holds work that is not saved, and a task outside the " <>
        "sandbox needs a worktree. Finish and archive that task first, or give this one " <>
        "another branch"

  def explain({:branch_checked_out, repo, branch}),
    do:
      "the branch #{branch} is checked out in the listed checkout of #{repo} or in a " <>
        "worktree of it, so the server could not take a sandboxed task's commits into " <>
        "it. Ask the user to switch that checkout to another branch, or give the task " <>
        "another branch"

  def explain({:no_base, repo, branch, reason}),
    do:
      "the server has not seen the default branch of #{repo}'s remote, so there is nothing " <>
        "published that a sandboxed task's branch #{branch} could start from" <>
        if(reason, do: ", and it could not fetch it because #{reason}", else: "")

  def explain(:in_use), do: "a task uses the workspace"
  def explain(:already_removed), do: "the workspace is gone already"
  def explain(:unknown), do: "the server could not say all that would be lost"
  def explain(:not_removable), do: "it is not a repository that the server kept"

  def explain({:partly_removed, reason}),
    do:
      "some of its files may already be gone, and the rest could not be deleted: " <>
        to_string(:file.format_error(reason))

  def explain({:copies_root, root}),
    do:
      "#{root} is where the repositories of sandboxed tasks go, and it already holds " <>
        "something else or is a link. The user has to move that away before a sandboxed " <>
        "task can start"

  def explain({:copy_outside, path}),
    do:
      "the task's repository at #{path} is not where the server keeps them, so the server " <>
        "neither uses nor deletes it. The user has to save what they want from it and delete " <>
        "it by hand"

  def explain({:never_seen, repo, reason}),
    do:
      "the server has not seen the remote of #{repo} yet, and a sandboxed task gets only " <>
        "what it has seen there" <>
        if(reason, do: " (#{reason})", else: "") <>
        ". The task can start once the remote has answered"

  def explain({:copies_overlap, repo, root}),
    do:
      "a listed repository, or the remote of #{repo}, is in the same place as #{root}, which " <>
        "holds the sandboxed tasks' repositories alone. The user has to move one of them " <>
        "before a sandboxed task can start"

  def explain({:sandbox, reason}), do: Joseph.Sandbox.explain(reason)

  def explain({:branch_in_use, repo, branch}),
    do:
      "a task's worktree has #{branch}, the default branch of #{repo}, checked out, so " <>
        "the direct lane cannot use it. Archive that task first"

  def explain({:direct_fetch, path, reason}),
    do:
      "The server could not bring the checkout of the default branch at #{path} up to date " <>
        "with the remote, so the task was not started and nothing was changed. " <>
        "It did not fetch, because #{reason}"

  def explain({:direct_sync, path, output}),
    do:
      "The server could not bring the checkout of the default branch at #{path} up to date " <>
        "with the remote, so the task was not started and nothing was changed. " <>
        "git said: #{output}"

  def explain({:direct_checkout, path, problem}) do
    found =
      case problem do
        {:uncommitted, files} ->
          "#{Joseph.Tasks.count(files, "file")} with changes that are not committed " <>
            "(#{Joseph.Tasks.some(files)})"

        {:off_branch, nil, branch} ->
          "no branch checked out, where #{branch} should be"

        {:off_branch, current, branch} ->
          "the branch #{current} checked out, where #{branch} should be"

        {:unpushed, count, branch} ->
          "#{Joseph.Tasks.count(count, "commit")} on #{branch} that the remote does not have"
      end

    "The checkout of the default branch at #{path}, where tasks on the direct lane work, " <>
      "is not as a finished task leaves it. It has #{found}. An earlier task or the user " <>
      "left that behind and it may be the only copy, so the task was not started and " <>
      "nothing was changed. Ask the user what to do with it. They can sort it out in that " <>
      "folder themselves, or have a task in a scratch workspace go there and either commit " <>
      "and push it or discard it, whichever they say. The direct lane works again once the " <>
      "checkout is clean, on the default branch and has nothing unpushed"
  end

  def explain(_reason), do: nil

  # Another caller can make a worktree for the same branch at the same
  # moment. The unique index lets one of them through.
  defp insert_worktree(source, workspace) do
    changeset =
      workspace |> Ecto.Changeset.change() |> Ecto.Changeset.unique_constraint([:repo, :branch])

    with {:error, _changeset} <- Repo.insert(changeset) do
      if workspace.copy,
        do: Copy.delete(workspace.path),
        else: Git.remove_worktree(source, workspace.path)

      {:error, {:workspace_exists, workspace.repo, workspace.branch}}
    end
  end

  # The direct lane's workspace has the default branch too, and is never a
  # task branch's.
  defp live_worktree(repo, branch) do
    Repo.one(
      from w in Workspace,
        where:
          w.type == "repo" and w.repo == ^repo and w.branch == ^branch and is_nil(w.removed_at),
        where: is_nil(w.lane) or w.lane != "direct"
    )
  end

  @name_part ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/
  @max_name 200

  # Where the named workspace `name` is: its path in the vault, which is
  # what identifies it, and its directory.
  defp named_path(name) do
    parts = String.split(name, "/")

    with true <- byte_size(name) <= @max_name,
         true <- Enum.all?(parts, &(&1 =~ @name_part)),
         {:ok, path} <- Vault.resolve(:workspaces, name) do
      {:ok, "workspaces/" <> name, path}
    else
      _ -> {:error, {:invalid_workspace_name, name}}
    end
  end

  defp add_named(name, vault_path, path) do
    if overlapping(vault_path) do
      {:error, {:name_taken, name}}
    else
      with :ok <- make_dir(path),
           {:ok, workspace} <-
             Repo.insert(%Workspace{type: "named", path: path, vault_path: vault_path}) do
        Joseph.Workspaces.Icons.detect_later("named", name)
        {:ok, workspace}
      end
    end
  end

  defp live_named(vault_path) do
    Repo.one(
      from w in Workspace,
        where: w.type == "named" and w.vault_path == ^vault_path and is_nil(w.removed_at)
    )
  end

  # The named workspace that holds `vault_path`, is held by it, or is it.
  defp overlapping(vault_path) do
    Repo.all(from w in Workspace, where: w.type == "named" and is_nil(w.removed_at))
    |> Enum.find(fn %Workspace{vault_path: other} ->
      other == vault_path or String.starts_with?(other, vault_path <> "/") or
        String.starts_with?(vault_path, other <> "/")
    end)
  end

  defp move_into_vault(workspace, name, vault_path, path) do
    from = workspace.path

    with :ok <- make_dir(Path.dirname(path)),
         :ok <- move(from, path) do
      workspace =
        workspace
        |> Ecto.Changeset.change(
          type: "named",
          path: path,
          vault_path: vault_path,
          ttl: nil,
          promoted_at: DateTime.utc_now()
        )
        |> Repo.update!()

      note(workspace, "workspace_promoted", %{from: from, name: name})
      Joseph.Workspaces.Icons.detect_later("named", name)
      {:ok, workspace}
    end
  end

  # A rename, or a copy when the vault is on another filesystem. The copy
  # is made beside the target and renamed, so the name never holds half a
  # directory.
  defp move(from, to) do
    case File.rename(from, to) do
      :ok -> :ok
      {:error, :exdev} -> copy_across(from, to)
      {:error, reason} -> {:error, {:file, to, reason}}
    end
  end

  defp copy_across(from, to) do
    temporary = Path.join(Path.dirname(to), ".#{Path.basename(to)}.#{Ecto.UUID.generate()}.tmp")

    with {_output, 0} <-
           System.cmd("cp", ["-a", from, temporary],
             stderr_to_stdout: true,
             env: Joseph.ServerEnv.child()
           ),
         :ok <- File.rename(temporary, to) do
      File.rm_rf(from)
      :ok
    else
      {output, _status} when is_binary(output) ->
        File.rm_rf(temporary)
        {:error, {:file, to, String.trim(output)}}

      {:error, reason} ->
        File.rm_rf(temporary)
        {:error, {:file, to, reason}}
    end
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

  # Whether `folder` can be made for a new workspace. It cannot while live
  # workspaces are in a folder that is not there and would be made with it:
  # they would then count as gone (`presence/1`), though the disk they are
  # on may only be unmounted.
  defp not_lost(folder) do
    from(w in Workspace,
      where: w.type in ["scratch", "repo"] and is_nil(w.removed_at) and not is_nil(w.path),
      where: is_nil(w.lane) or w.lane != "direct",
      select: w.path
    )
    |> Repo.all()
    |> Enum.map(&Path.dirname/1)
    |> Enum.uniq()
    |> Enum.find(&(inside?(folder, &1) and File.stat(&1) == {:error, :enoent}))
    |> case do
      nil -> :ok
      missing -> {:error, {:folder_missing, missing}}
    end
  end

  defp make_dir(path) do
    with {:error, reason} <- File.mkdir_p(path), do: {:error, {:file, path, reason}}
  end

  defp scratch_ttl do
    :joseph
    |> Application.get_env(:workspaces, [])
    |> Keyword.get(:scratch_ttl, @default_scratch_ttl)
  end
end
