defmodule Joseph.Workspaces.GitTimeoutTest do
  # Changes application config, so it runs alone.
  use ExUnit.Case, async: false

  alias Joseph.Workspaces.Git

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {_, 0} = System.cmd("git", ["init", "--quiet", dir])

    # A remote whose upload-pack hangs: git runs the command through a shell.
    {_, 0} = System.cmd("git", ["-C", dir, "remote", "add", "origin", dir])
    {_, 0} = System.cmd("git", ["-C", dir, "config", "remote.origin.uploadpack", "sleep 30 #"])

    git = Application.get_env(:joseph, :git_timeout)
    local = Application.get_env(:joseph, :git_local_timeout)

    on_exit(fn ->
      restore(:git_timeout, git)
      restore(:git_local_timeout, local)
    end)

    :ok
  end

  test "a command that talks to a remote gives up after git_timeout", %{tmp_dir: dir} do
    Application.put_env(:joseph, :git_timeout, 500)

    started = System.monotonic_time(:millisecond)
    assert {:error, {:git, message}} = Git.fetch(dir, "origin")
    assert System.monotonic_time(:millisecond) - started < 10_000
    assert message == "git fetch gave no answer in 500 ms"
  end

  test "the message gives whole seconds when the limit is that long", %{tmp_dir: dir} do
    Application.put_env(:joseph, :git_timeout, 1_000)
    assert {:error, {:git, "git fetch gave no answer in 1 seconds"}} = Git.fetch(dir, "origin")
  end

  test "a local command is not held to git_timeout", %{tmp_dir: dir} do
    Application.put_env(:joseph, :git_timeout, 1)
    assert {:ok, _} = Git.output(dir, ["rev-parse", "--git-dir"])
    assert Git.repository?(dir)
  end

  test "a local command that hangs gives up after git_local_timeout", %{tmp_dir: dir} do
    Application.put_env(:joseph, :git_local_timeout, 500)

    assert {:error, {:git, "git slow gave no answer in 500 ms"}} =
             Git.output(dir, ["-c", "alias.slow=!sleep 30", "slow"])
  end

  defp restore(key, nil), do: Application.delete_env(:joseph, key)
  defp restore(key, value), do: Application.put_env(:joseph, key, value)
end
