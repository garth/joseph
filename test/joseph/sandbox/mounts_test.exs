defmodule Joseph.Sandbox.MountsTest do
  use ExUnit.Case, async: true

  import Joseph.SandboxHelpers, only: [pairs: 2]

  alias Joseph.Sandbox.Mounts

  defp args(spec \\ %{}) do
    Mounts.args(
      Map.merge(
        %{
          home: {"/data/sandboxes/a/home", "/home/user"},
          tmp: "/data/sandboxes/a/tmp",
          cwd: "/w"
        },
        spec
      )
    )
  end

  test "the task has namespaces of its own and dies with the launcher" do
    args = args()

    for option <-
          ~w(--die-with-parent --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup),
        do: assert(option in args)

    # The network is the machine's own in this phase, and the terminal is
    # the one tmux gave.
    refute "--unshare-net" in args
    refute "--share-net" in args
    # Bubblewrap's own root is closed once everything is mounted in it.
    assert Enum.take(args, -4) == ["--remount-ro", "/", "--chdir", "/w"]
  end

  test "the home is the task's own at the user's path, and /tmp its own" do
    writable = pairs(args(), "--bind")
    assert {"/data/sandboxes/a/home", "/home/user"} in writable
    assert {"/data/sandboxes/a/tmp", "/tmp"} in writable
  end

  test "nothing is mounted whole: no root, no /home, /var, /run or /etc" do
    args = args(%{write: ["/w"], read: ["/r"]})
    bound = pairs(args, "--bind") ++ pairs(args, "--ro-bind") ++ pairs(args, "--ro-bind-try")

    for {from, to} <- bound,
        place <- ["/", "/home", "/var", "/run", "/etc", "/nix", "/nix/var"] do
      refute from == place, "#{place} is mounted"
      refute to == place, "something is mounted at #{place}"
    end

    assert {"/nix/store", "/nix/store"} in pairs(args, "--ro-bind-try")
    # /run is empty but for what is mounted in it.
    assert tmpfs(args) == ["--tmpfs", "/run"]
  end

  test "a folder can be mounted at another path than its own, to read or to write" do
    args =
      args(%{
        write_at: [{"/srv/real/cache", "/opt/cache"}],
        read_at: [{"/srv/real/tools", "/opt/tools"}]
      })

    assert {"/srv/real/cache", "/opt/cache"} in pairs(args, "--bind")
    assert {"/srv/real/tools", "/opt/tools"} in pairs(args, "--ro-bind")
    refute "/srv/real/cache" in for({_from, to} <- pairs(args, "--bind"), do: to)
  end

  defp tmpfs(args) do
    index = Enum.find_index(args, &(&1 == "--tmpfs"))
    Enum.slice(args, index, 2)
  end

  test "of /etc only names from a list are there, and none of them holds a secret" do
    args = args()

    etc =
      for {_from, to} <- pairs(args, "--ro-bind") ++ pairs(args, "--symlink"),
          String.starts_with?(to, "/etc/"),
          do: Path.basename(to)

    assert "passwd" in etc
    for name <- ~w(shadow sudoers ssh machine-id NIXOS secrets), do: refute(name in etc)
  end

  test "a folder inside another is mounted after it, and stays writable inside a read-only one" do
    args =
      args(%{
        write: ["/repo/.git/worktrees/x", "/repo/.git/objects", "/w"],
        read: ["/repo/.git", "/w/vendor"],
        read_at: [{"/data/sandboxes/a/attachments", "/data/uploads"}]
      })

    order = for option <- ~w(--bind --ro-bind), {_from, to} <- pairs(args, option), do: to
    position = fn path -> Enum.find_index(args, &(&1 == path)) end

    assert "/repo/.git" in order
    assert position.("/repo/.git") < position.("/repo/.git/objects")
    assert position.("/repo/.git") < position.("/repo/.git/worktrees/x")
    assert {"/repo/.git/objects", "/repo/.git/objects"} in pairs(args, "--bind")
    assert {"/repo/.git", "/repo/.git"} in pairs(args, "--ro-bind")
    # A read-only folder inside a writable one stays read-only.
    assert {"/w/vendor", "/w/vendor"} in pairs(args, "--ro-bind")
    assert {"/data/sandboxes/a/attachments", "/data/uploads"} in pairs(args, "--ro-bind")
  end

  test "the options are made from the list, and every mount in them is on it" do
    spec = %{
      home: {"/data/sandboxes/a/home", "/home/user"},
      tmp: "/data/sandboxes/a/tmp",
      cwd: "/w",
      write: ["/w"],
      read: ["/r"],
      links: [{"/w/target", "/home/user/link"}]
    }

    options = %{
      read: "--ro-bind",
      read_try: "--ro-bind-try",
      write: "--bind",
      link: "--symlink"
    }

    list = Mounts.list(spec)
    args = Mounts.args(spec, list)

    for {mode, option} <- options do
      on_list = for {^mode, from, to} <- list, do: {from, to}
      assert on_list == pairs(args, option)
      assert on_list != []
    end

    assert {:read, "/etc/passwd", "/etc/passwd"} in list

    # The options are made from the list they are given, the one the
    # sandbox checked, and not from the spec again.
    checked = [{:read, "/checked", "/checked"} | List.delete(list, {:read, "/r", "/r"})]
    args = Mounts.args(spec, checked)
    assert {"/checked", "/checked"} in pairs(args, "--ro-bind")
    refute {"/r", "/r"} in pairs(args, "--ro-bind")
    assert Mounts.args(spec) == Mounts.args(spec, list)
  end

  test "one place asked for both ways is writable" do
    args = args(%{write: ["/both"], read: ["/both"]})
    last = args |> Enum.chunk_every(3, 1, :discard) |> Enum.filter(&(List.last(&1) == "/both"))
    assert last |> List.last() |> List.first() == "--bind"
  end
end
