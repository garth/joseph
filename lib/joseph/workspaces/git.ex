defmodule Joseph.Workspaces.Git do
  @moduledoc """
  The git commands the server runs to manage worktrees.
  """

  @doc "Runs git in `dir`. Returns `:ok` or `{:error, {:git, output}}`."
  def run(dir, args) do
    case System.cmd("git", ["-C", dir | args], stderr_to_stdout: true, env: env()) do
      {_output, 0} -> :ok
      {output, _status} -> {:error, {:git, String.trim(output)}}
    end
  rescue
    error in ErlangError -> {:error, {:git, Exception.message(error)}}
  end

  @doc "Runs git in `dir`. Returns `{:ok, output}` or `{:error, {:git, output}}`."
  def output(dir, args) do
    case System.cmd("git", ["-C", dir | args], stderr_to_stdout: true, env: env()) do
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, {:git, String.trim(output)}}
    end
  rescue
    error in ErlangError -> {:error, {:git, Exception.message(error)}}
  end

  @doc """
  What the worktree at `dir` holds that exists nowhere else. `branch` is
  the branch the worktree was made for.

  Returns `{:ok, %{uncommitted: paths, unpushed: count, remote?: boolean}}`:

    * `uncommitted` lists the files with changes that are not committed,
      and the files git neither tracks nor ignores
    * `unpushed` counts the commits on `branch`, or on whatever is checked
      out, that are on no remote and on no other local branch. A branch
      that has only what it was created from therefore counts none, even
      when the branch it came from is itself ahead of the remote.
    * `remote?` says whether the repository has a remote to push to

  Nothing is fetched, so the answer is about what this machine last saw of
  the remote, which a push brings up to date.
  """
  def unsaved(dir, branch) do
    with {:ok, status} <- output(dir, ["status", "--porcelain"]),
         {:ok, remotes} <- output(dir, ["remote"]),
         {:ok, count} <- output(dir, ["rev-list", "--count" | mine(dir, branch)]) do
      {:ok,
       %{
         uncommitted: status |> String.split("\n", trim: true) |> Enum.map(&porcelain_path/1),
         unpushed: count |> String.trim() |> String.to_integer(),
         remote?: String.trim(remotes) != ""
       }}
    end
  end

  @doc "Whether a remote has a branch called `branch`, as far as this machine has seen."
  def pushed?(dir, branch) do
    match?(
      {:ok, refs} when refs != "",
      output(dir, ["for-each-ref", "--format=%(refname)", "refs/remotes/*/" <> branch])
    )
  end

  # The revisions that pick out the commits only this worktree's branch has.
  defp mine(dir, branch) do
    current =
      case output(dir, ["symbolic-ref", "--quiet", "--short", "HEAD"]) do
        {:ok, name} -> String.trim(name)
        _detached -> nil
      end

    own = Enum.uniq(for name <- [branch, current], is_binary(name), name != "", do: name)
    tips = for name <- own, branch_exists?(dir, name), do: "refs/heads/" <> name

    ["HEAD" | tips] ++
      ["--not", "--remotes"] ++ Enum.map(own, &("--exclude=" <> &1)) ++ ["--branches"]
  end

  # A line of `git status --porcelain` is two status letters, a space and
  # the path.
  defp porcelain_path(line), do: String.slice(line, 3..-1//1)

  def repository?(dir), do: File.dir?(dir) and run(dir, ["rev-parse", "--git-dir"]) == :ok

  @doc "Whether `name` is a name git accepts for a branch."
  def valid_branch?(name) do
    match?(
      {_, 0},
      System.cmd("git", ["check-ref-format", "--branch", name], stderr_to_stdout: true)
    )
  end

  def branch_exists?(dir, branch) do
    run(dir, ["show-ref", "--verify", "--quiet", "refs/heads/" <> branch]) == :ok
  end

  @doc """
  Adds a worktree at `path` on `branch`. A branch that does not exist yet
  is created from the repository's current commit.
  """
  def add_worktree(dir, path, branch) do
    if branch_exists?(dir, branch) do
      run(dir, ["worktree", "add", path, branch])
    else
      run(dir, ["worktree", "add", "-b", branch, path])
    end
  end

  @doc """
  Removes the worktree at `path` and leaves its branch. Git refuses when
  the worktree has changes that are not committed or files it does not
  track, and nothing is removed then.
  """
  def remove_worktree(dir, path) do
    if File.dir?(path) do
      run(dir, ["worktree", "remove", path])
    else
      run(dir, ["worktree", "prune"])
    end
  end

  # Git must not stop to ask for anything.
  defp env, do: [{"GIT_TERMINAL_PROMPT", "0"}]
end
