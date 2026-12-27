defmodule Joseph.Workspaces.Push do
  @moduledoc """
  The push the server makes for a sandboxed task, which has no sign-in
  for the remote: its own branch, and the pull request for it.

  What it pushes is fixed here and not by the task. Only the branch the
  workspace was made with is pushed, to the branch of the same name on
  the repository's remote, never the remote's default branch and never
  with force. The push runs through `Joseph.Workspaces.Git`, so nothing
  the task wrote in the repository's settings or hooks is run. A
  repository under `sandbox.no_push` in the policy is not pushed at all.

  Where it pushes is the server's to say as well. Git runs in the listed
  checkout (`Joseph.Workspaces.repo_path/1`) and never in the task's
  worktree, so the remote, its address and the repository's name for
  `gh` are read from settings the task cannot write, and the branch the
  worktree is on is the one the repository itself records for it. The
  remote's default branch is asked of the remote each time: the
  repository's record of it is a ref, which the task can write.

  The pull request is opened with `gh` when the policy has tasks end with
  one (`repo_finish`), with the title and text the task gives. One that
  is open already is given back as it is.
  """

  alias Joseph.{Policy, Sessions, Workspaces}
  alias Joseph.Sessions.Session
  alias Joseph.Workspaces.{Git, Workspace}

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
    workspace = session.workspace_id && Workspaces.get(session.workspace_id)

    with {:ok, title} <- title(title),
         {:ok, branch} <- branch(workspace),
         :ok <- allowed(workspace),
         {:ok, source} <- source(workspace),
         :ok <- on_branch(source, workspace, branch),
         {:ok, remote} <- remote(source),
         {:ok, default} <- default(source, remote, branch),
         :ok <- push(source, remote, branch) do
      {url, note} = pull_request(workspace, remote, default, title, body(body))
      if url, do: Sessions.set_pr_url(session.id, url, %{sender: "session/" <> session.id})

      {:ok, %{branch: branch, remote: remote, pr_url: url, note: note}}
    else
      {:refused, reason} -> {:error, {:push, reason}}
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

  defp branch(%Workspace{type: "repo", removed_at: nil, branch: branch, path: path} = workspace)
       when is_binary(branch) do
    cond do
      Workspaces.task_branch(workspace) == nil ->
        {:refused, "the task works on the repository's own checkout and has no branch of its own"}

      not File.dir?(path) ->
        {:refused, "the task's worktree is gone"}

      true ->
        {:ok, branch}
    end
  end

  defp branch(_workspace),
    do: {:refused, "only a task with a branch of its own in a repository has one to push"}

  # The listed checkout, which is where every git command of a push runs.
  defp source(%Workspace{repo: repo}) do
    path = Workspaces.repo_path(repo)

    if is_binary(path) and Git.repository?(path),
      do: {:ok, path},
      else: {:refused, "the repository #{repo} is not listed any more, or is not one git reads"}
  end

  # The branch the worktree is on, by the repository's own record of its
  # worktrees.
  defp on_branch(source, %Workspace{path: path}, branch) do
    case Git.worktree_branch(source, path) do
      {:ok, ^branch} ->
        :ok

      {:ok, _other} ->
        {:refused,
         "the worktree is not on the task's branch, #{branch}, which is the only one the " <>
           "server pushes"}

      :none ->
        {:refused, "the repository does not list the task's worktree as one of its own"}
    end
  end

  defp allowed(%Workspace{repo: repo}) do
    case Policy.load() do
      {:ok, policy} ->
        if Policy.push?(policy, repo),
          do: :ok,
          else:
            {:refused,
             "the policy keeps the server from pushing for this repository " <>
               "(sandbox.no_push), so the work stays in the worktree until the user says " <>
               "otherwise"}

      _ ->
        {:refused, "the policy could not be read"}
    end
  end

  defp remote(path) do
    case Git.remote(path) do
      nil -> {:refused, "the repository has no remote"}
      remote -> {:ok, remote}
    end
  end

  # The remote's default branch has to be known, and to be another. The
  # remote is asked, since the repository's record of it is a ref.
  defp default(path, remote, branch) do
    case Git.default_branch(path, remote, record: false) do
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

  defp push(path, remote, branch) do
    case Git.push_or_refused(path, remote, branch) do
      :ok -> :ok
      {:refused, reason} -> {:refused, reason}
      {:failed, reason} -> {:refused, reason}
    end
  end

  defp pull_request(workspace, remote, base, title, body) do
    cond do
      Policy.repo_finish() != "pull-request" ->
        {nil, nil}

      url = Workspaces.pull_request(workspace) ->
        {url, nil}

      true ->
        case Workspaces.open_pull_request(workspace, remote, base, title, body) do
          {:ok, url} ->
            {url, nil}

          :failed ->
            {nil,
             "The branch is pushed, but the pull request could not be opened. Say so in " <>
               "needs_attention when you complete the task."}

          _none ->
            {nil,
             "The branch is pushed. The server opens pull requests only on a repository " <>
               "its gh command knows, so there is none here."}
        end
    end
  end
end
