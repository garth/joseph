defmodule Joseph.Workspaces.GitTimeoutTest do
  # Changes application config, so it runs alone.
  use ExUnit.Case, async: false

  alias Joseph.Workspaces.Git

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {_, 0} = System.cmd("git", ["init", "--quiet", dir])

    # A remote that takes the connection and never says anything.
    {:ok, socket} = :gen_tcp.listen(0, active: false, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    url = "git://127.0.0.1:#{port}/a.git"
    {_, 0} = System.cmd("git", ["-C", dir, "remote", "add", "origin", url])

    git = Application.get_env(:joseph, :git_timeout)
    local = Application.get_env(:joseph, :git_local_timeout)
    hosts = Application.get_env(:joseph, :git_hosts)
    # A host the server's git may fetch from (`Joseph.Workspaces.Git.Hosts`).
    Application.put_env(:joseph, :git_hosts, ["127.0.0.1"])

    on_exit(fn ->
      restore(:git_timeout, git)
      restore(:git_local_timeout, local)
      restore(:git_hosts, hosts)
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

  test "a local command gives up after git_local_timeout", %{tmp_dir: dir} do
    Application.put_env(:joseph, :git_local_timeout, 1)

    assert {:error, {:git, "git status gave no answer in 1 ms"}} =
             Git.output(dir, ["status", "--porcelain"])
  end

  defp restore(key, nil), do: Application.delete_env(:joseph, key)
  defp restore(key, value), do: Application.put_env(:joseph, key, value)
end
