defmodule Joseph.Workspaces.Push do
  @moduledoc """
  The push the server makes for a sandboxed task, which has no sign-in
  for the remote: its own branch, and the pull request for it.

  What it pushes is fixed here and not by the task. The branch is the one
  the task was given when it was created, which the session keeps: the
  workspace's row and the task's repository must both still be on it.
  The server takes that branch as it stands into the listed checkout, to a
  ref of its own (`Joseph.Workspaces.Copy.snapshot/3`), and pushes the commit it then
  holds, by its id, to the branch of the same name on the repository's
  remote. So what leaves the machine is what the server took, whatever
  the task does to its repository meanwhile. It is never the remote's
  default branch, never forced, and tags do not go with it. A repository
  under `sandbox.no_push` in the policy is not pushed at all, and neither
  is anything while the policy cannot be read.

  Where it pushes is the server's to say as well. Git with the server's
  reach runs in the listed checkout (`Joseph.Workspaces.repo_path/1`) and
  never in the task's repository, so the remote, its address and the
  repository's name for `gh` are read from settings the task cannot
  write. The push goes to the address the remote is fetched from, and a
  remote with another address for pushes is refused. That address is
  worked out once (`Joseph.Workspaces.Git.push_address/2`), and everything
  of the push then uses it: the question which branch is the remote's
  default, asked after the commit is fixed, the push itself, and the name
  of the repository for the pull request.

  The pull request is opened with `gh` when the policy has tasks end with
  one (`repo_finish`), with the title and text the task gives, against
  the default branch of the repository `gh` opens it in. One that is open
  already, from this branch of the repository pushed to and against that
  base, is given back as it is.
  """

  alias Joseph.{Policy, Sessions, Workspaces}
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces.{Copy, Git, Workspace}
  alias Joseph.Workspaces.Git.Hosts

  @title 256
  @body 65_536

  @doc """
  Pushes the branch of `session`'s workspace and opens its pull request.

  `{:ok, %{branch: branch, remote: remote, pr_url: url_or_nil, note:
  note_or_nil}}` once the branch is pushed: the note says why there is no
  pull request when one was due. `{:error, {:push, reason}}` when it was
  not pushed, with the reason in the server's own words.
  """
  def run(%Session{} = session, title, body) do
    with {:ok, title} <- title(title),
         {:ok, pushed} <- held(session, &pushed(session, &1)) do
      {url, note} = pull_request(pushed, title, body(body))

      note =
        [note | pushed.notes]
        |> Enum.reject(&is_nil/1)
        |> Enum.join(" ")
        |> then(&(&1 != "" && &1))

      # Outside the lock, since this waits for the session's own process.
      if url, do: Sessions.set_pr_url(session.id, url, %{sender: "session/" <> session.id})

      {:ok, %{branch: pushed.branch, remote: pushed.remote, pr_url: url, note: note || nil}}
    else
      {:refused, reason} -> {:error, {:push, reason}}
    end
  end

  # From the first check to the last note, one push of a workspace runs at
  # a time, and the workspace is neither removed nor given to another task
  # meanwhile: the row is read again under its lock. What is pushed is
  # one commit, by its id, to one address.
  defp pushed(session, workspace) do
    with {:ok, branch} <- branch(session, workspace),
         :ok <- allowed(workspace),
         {:ok, source} <- source(workspace),
         {:ok, remote} <- remote(source),
         {:ok, address} <- Git.push_address(source, remote),
         :ok <- plain(address),
         {:ok, id} <- snapshot(source, workspace, branch),
         {:ok, default} <- default(source, remote, address, branch),
         :ok <- push(source, remote, address, id, branch) do
      {:ok,
       %{
         workspace: workspace,
         source: source,
         branch: branch,
         remote: remote,
         address: address,
         default: default,
         notes: keep(source, workspace.path, remote, branch, id)
       }}
    end
  end

  defp held(%Session{workspace_id: id}, fun) do
    with %Workspace{} = workspace <- id && Workspaces.get(id),
         {:error, reason} when reason in [:workspace_removed, :workspace_changed] <-
           Workspaces.occupy(workspace, fun) do
      {:refused, "the task's repository is gone"}
    else
      nil ->
        own(nil)

      {:error, {:git, reason}} ->
        {:refused, "the server cannot use the task's repository: #{reason}"}

      result ->
        result
    end
  end

  # What this machine notes of a push that the remote took: the listed
  # checkout's branch moves on to it, and the task's repository learns
  # that the remote has its branch. The branch stays pushed when either
  # fails, and the task is told which did.
  defp keep(source, path, remote, branch, id) do
    recorded =
      with {:error, {:git, reason}} <- Copy.record(source, path, branch, id),
           do:
             "The listed checkout's own branch #{branch} stays where it was: #{reason}. Say so " <>
               "in needs_attention when you complete the task."

    learnt =
      with :ok <- Copy.seen(source, remote, branch, id),
           :ok <- Copy.refresh(source, path) do
        :ok
      else
        _error ->
          "The task's repository could not be told that the remote has the branch, so git " <>
            "status there still counts its commits as not pushed. fetch_remote brings it up " <>
            "to date."
      end

    Enum.reject([recorded, learnt], &(&1 == :ok))
  end

  @doc """
  Fetches from the remote of `session`'s repository and brings what is
  new into the task's own repository, which cannot reach the remote
  itself.

  The fetch is the server's own look at the remote, in the listed checkout
  (`Joseph.Workspaces.Git.look/2`). What it brought then goes to the
  task's repository (`Joseph.Workspaces.Copy.refresh/2`). One fetch of a
  repository runs at a time, and the remote is not asked again within
  `config :joseph, :fetch_gap` milliseconds (15 seconds by default) of
  the last time, whether that worked or not, so a task that asks in a
  loop does not keep the server at the remote.

  `{:ok, %{remote: remote, asked: boolean}}`, with `asked` false when the
  remote was asked moments ago, or `{:error, {:fetch, reason}}` in the
  server's own words.
  """
  def fetch(%Session{} = session) do
    workspace = session.workspace_id && Workspaces.get(session.workspace_id)

    # The remote is asked before the workspace is held, as that can take a
    # while and concerns the listed checkout alone.
    with :ok <- own(workspace),
         {:ok, source} <- source(workspace),
         {:ok, remote} <- remote(source),
         {:ok, asked} <- fetched(workspace.repo, source, remote),
         :ok <- held(session, &with(:ok <- own(&1), do: refreshed(source, &1.path))) do
      {:ok, %{remote: remote, asked: asked}}
    else
      {:refused, reason} -> {:error, {:fetch, reason}}
    end
  end

  defp fetched(repo, source, remote) do
    key = {__MODULE__, :fetched, repo}

    :global.trans({key, self()}, fn ->
      now = System.monotonic_time(:millisecond)
      gap = Application.get_env(:joseph, :fetch_gap, 15_000)

      case :persistent_term.get(key, nil) do
        {last, :ok} when now - last < gap ->
          {:ok, false}

        {last, refused} when now - last < gap ->
          refused

        _ ->
          result =
            with {_refused_or_failed, reason} <- Git.look(source, remote), do: {:refused, reason}

          # A failure counts too: a remote that is down is the one that must
          # not be asked again at once.
          :persistent_term.put(key, {System.monotonic_time(:millisecond), result})
          with :ok <- result, do: {:ok, true}
      end
    end)
  end

  defp refreshed(source, path) do
    case Copy.refresh(source, path) do
      :ok -> :ok
      {:error, {:git, reason}} -> {:refused, reason}
    end
  end

  defp title(title) do
    title = title |> String.replace(~r/\s+/, " ") |> String.trim()

    cond do
      title == "" -> {:refused, "the pull request needs a title"}
      String.length(title) > @title -> {:refused, "the title is longer than #{@title} characters"}
      true -> {:ok, title}
    end
  end

  defp body(body) when is_binary(body), do: String.slice(body, 0, @body)
  defp body(_body), do: ""

  # The branch is the one the task was created with. A row that names
  # another, or a repository switched to another, pushes nothing.
  defp branch(%Session{branch: branch}, workspace) when is_binary(branch) do
    with :ok <- own(workspace), do: on_branch(workspace, branch)
  end

  defp branch(_session, workspace), do: with(:ok <- own(workspace), do: own(nil))

  defp on_branch(%Workspace{path: path} = workspace, branch) do
    cond do
      workspace.branch != branch ->
        {:refused, "the task's workspace is no longer the one made for its branch, #{branch}"}

      Copy.current_branch(path) != branch ->
        {:refused,
         "the task's repository is not on the task's branch, #{branch}, which is the only " <>
           "one the server pushes"}

      true ->
        {:ok, branch}
    end
  end

  # Only a sandboxed task on a repository has a repository of its own.
  defp own(%Workspace{type: "repo", copy: true, removed_at: nil, path: path}) do
    cond do
      not File.dir?(path) -> {:refused, "the task's repository is gone"}
      not Copy.placed?(path) -> {:refused, "the task's repository is not where they are kept"}
      true -> :ok
    end
  end

  defp own(_workspace),
    do: {:refused, "only a sandboxed task with a branch and a repository of its own has one"}

  # The listed checkout, which is where every git command that reaches a
  # remote runs.
  defp source(%Workspace{repo: repo}) do
    path = Workspaces.repo_path(repo)

    if is_binary(path) and Git.repository?(path),
      do: {:ok, path},
      else: {:refused, "the repository #{repo} is not listed any more, or is not one git reads"}
  end

  # The file itself has to be there and whole: a policy that was lost
  # allows nothing.
  defp allowed(%Workspace{repo: repo}) do
    case Policy.load_own() do
      {:ok, policy} ->
        if Policy.push?(policy, repo),
          do: :ok,
          else:
            {:refused,
             "the policy keeps the server from pushing for this repository " <>
               "(sandbox.no_push), so the work stays on this machine until the user says " <>
               "otherwise"}

      _ ->
        {:refused, "the policy could not be read, so the server cannot tell that it may push"}
    end
  end

  defp remote(path) do
    case Git.remote(path) do
      nil -> {:refused, "the repository has no remote"}
      remote -> {:ok, remote}
    end
  end

  # An address of another form can hold a password or a token.
  defp plain(address) do
    if Hosts.plain(address),
      do: :ok,
      else:
        {:refused,
         "the remote's address is not of a plain form (https://host/path, " <>
           "ssh://user@host/path or user@host:path), so it may hold a password or a token. " <>
           "The user has to take that out of the address and leave the sign-in to git's " <>
           "credential helper"}
  end

  # The remote's default branch has to be known, and to be another. The
  # remote is asked, at the address the push goes to.
  defp default(path, remote, address, branch) do
    case Git.default_branch(path, remote, record: false, address: address) do
      nil ->
        {:refused,
         "the remote's default branch could not be found, so the server cannot tell that " <>
           "this is not it"}

      ^branch ->
        {:refused, "#{branch} is the remote's default branch, which the server never pushes"}

      default ->
        {:ok, default}
    end
  end

  defp snapshot(source, %Workspace{path: path}, branch) do
    case Copy.snapshot(source, path, branch) do
      {:ok, id} -> {:ok, id}
      {:error, {:git, reason}} -> {:refused, reason}
    end
  end

  defp push(path, remote, address, id, branch) do
    case Git.push_or_refused(path, remote, address, id, branch) do
      :ok -> :ok
      {:refused, reason} -> {:refused, reason}
      {:failed, reason} -> {:refused, reason}
    end
  end

  # Without a name for the repository the branch went to, nothing says
  # whose branch a pull request would be for.
  defp pull_request(%{workspace: workspace} = push, title, body) do
    with "pull-request" <- Policy.repo_finish(),
         pushed when is_binary(pushed) <- repository(push.address) || :none,
         {:ok, target, base} <- base(push.source, push.remote, pushed, push.default) do
      cond do
        url = Workspaces.open_pull_request_of(workspace, target, pushed, base) ->
          {url, nil}

        true ->
          case Workspaces.open_pull_request(workspace, target, pushed, base, title, body) do
            {:ok, url} ->
              {url, nil}

            :failed ->
              {nil,
               "The branch is pushed, but the pull request could not be opened. Say so in " <>
                 "needs_attention when you complete the task."}

            :unknown_address ->
              {nil,
               "The branch is pushed and gh opened a pull request, but the address it gave " <>
                 "is not on the remote's host, so the server did not record it. Say so in " <>
                 "needs_attention when you complete the task."}

            _none ->
              {nil, none()}
          end
      end
    else
      :none -> {nil, none()}
      _no_pull_request_due -> {nil, nil}
    end
  end

  defp none,
    do:
      "The branch is pushed. The server opens pull requests only on a repository its gh " <>
        "command knows, and whose default branch it can find, so there is none here."

  # The tests push to a folder, and give here the address it stands for.
  defp repository(address) do
    case Application.get_env(:joseph, :git_push_local) do
      stands_for when is_binary(stands_for) -> Workspaces.repo_name(stands_for)
      _ -> Workspaces.repo_name(address)
    end
  end

  # The repository a pull request is opened in and the branch it is
  # against, which is that repository's default branch. It is the one
  # pushed to, unless the checkout names another to work against
  # (`upstream`, `github`), whose default branch is then the checkout's
  # record of it, or asked.
  defp base(source, remote, pushed, default) do
    case Workspaces.pull_request_remote(source) do
      other when other in [nil, remote] ->
        {:ok, pushed, default}

      other ->
        with target when is_binary(target) <-
               Workspaces.repo_name(Git.remote_url(source, other) || ""),
             branch when is_binary(branch) <- Git.default_branch(source, other) do
          {:ok, target, branch}
        else
          _ -> :none
        end
    end
  end
end
