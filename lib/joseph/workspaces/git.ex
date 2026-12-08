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
