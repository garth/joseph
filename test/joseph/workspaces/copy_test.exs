defmodule Joseph.Workspaces.CopyTest do
  # A sandboxed task's own repository, on real git repositories in the
  # temporary directory: a listed checkout with a bare repository for its
  # remote, and the task's repository made from it.
  use ExUnit.Case, async: false

  alias Joseph.Workspaces.Copy

  @moduletag :bwrap

  setup do
    base = Path.join(System.tmp_dir!(), "joseph-test/copy-#{System.unique_integer([:positive])}")
    source = Path.join(base, "source")
    remote = Path.join(base, "remote.git")
    path = Path.join(base, "task")

    File.mkdir_p!(source)
    git!(source, ["init", "--quiet", "--initial-branch", "main"])
    commit!(source, "README.md", "hello\n", "first")
    git!(source, ["init", "--quiet", "--bare", "--initial-branch", "main", remote])
    git!(source, ["remote", "add", "origin", remote])
    git!(source, ["tag", "v1"])
    git!(source, ["push", "--quiet", "origin", "main", "v1"])
    git!(source, ["remote", "set-head", "origin", "main"])

    jail = Application.get_env(:joseph, :git_jail)
    Application.put_env(:joseph, :git_jail, System.find_executable("bwrap"))

    on_exit(fn ->
      if jail,
        do: Application.put_env(:joseph, :git_jail, jail),
        else: Application.delete_env(:joseph, :git_jail)

      File.rm_rf!(base)
    end)

    %{base: base, source: source, remote: remote, path: path}
  end

  describe "create/4" do
    test "makes a repository of its own on the task's branch", context do
      %{source: source, path: path} = context
      assert :ok = Copy.create(source, path, "task", "refs/remotes/origin/main")

      assert File.dir?(Path.join(path, ".git"))
      assert File.read!(Path.join(path, "README.md")) == "hello\n"
      assert Copy.current_branch(path) == "task"
      assert git!(path, ["rev-parse", "task"]) == git!(source, ["rev-parse", "origin/main"])

      assert git!(path, ["rev-parse", "origin/main"]) ==
               git!(source, ["rev-parse", "origin/main"])

      assert git!(path, ["tag"]) == "v1"

      # Nothing is borrowed from the listed checkout, and nothing points at it.
      refute File.exists?(Path.join(path, ".git/objects/info/alternates"))
      refute File.read!(Path.join(path, ".git/config")) =~ source
      assert git!(path, ["remote", "get-url", "origin"]) == context.remote

      # And the listed checkout has no branch for it yet.
      assert {_, 1} = git(source, ["rev-parse", "--verify", "--quiet", "refs/heads/task"])
    end

    test "leaves behind what only the listed checkout has", context do
      %{source: source, path: path} = context
      git!(source, ["checkout", "--quiet", "-b", "private"])
      commit!(source, "secret.txt", "only here\n", "private work")
      git!(source, ["tag", "mine"])
      git!(source, ["stash", "list"])
      git!(source, ["checkout", "--quiet", "main"])
      private = git!(source, ["rev-parse", "private"])

      assert :ok = Copy.create(source, path, "task", "refs/remotes/origin/main")

      assert {_, status} = git(path, ["cat-file", "-e", private])
      assert status != 0
      assert git!(path, ["tag"]) == "v1"

      assert git!(path, ["for-each-ref", "--format=%(refname)", "refs/heads"]) ==
               "refs/heads/task"
    end

    test "starts at the listed checkout's branch of that name when it has one", context do
      %{source: source, path: path} = context
      git!(source, ["checkout", "--quiet", "-b", "task"])
      commit!(source, "kept.txt", "from before\n", "an earlier task's work")
      git!(source, ["checkout", "--quiet", "main"])

      assert :ok = Copy.create(source, path, "task", "refs/remotes/origin/main")
      assert File.read!(Path.join(path, "kept.txt")) == "from before\n"
    end

    test "gives the remote's address without what signs in" do
      assert Copy.public_url("https://user:token@example.com/a/b.git?x=1") ==
               "https://example.com/a/b.git"

      assert Copy.public_url("ssh://git:pw@example.com:22/a/b.git") ==
               "ssh://git@example.com:22/a/b.git"

      assert Copy.public_url("git@example.com:a/b.git") == "git@example.com:a/b.git"
      assert Copy.public_url("/srv/git/b.git") == "/srv/git/b.git"
      assert Copy.public_url("ext::sh -c 'x'") == nil
    end

    test "needs a sandbox for git", context do
      Application.delete_env(:joseph, :git_jail)
      assert {:error, {:git, reason}} = Copy.create(context.source, context.path, "task", nil)
      assert reason =~ "no sandbox for git"
      refute File.exists?(context.path)
    end
  end

  describe "refresh/2" do
    setup context do
      :ok = Copy.create(context.source, context.path, "task", "refs/remotes/origin/main")
    end

    test "brings new commits, new branches at old commits, and drops what went", context do
      %{source: source, path: path} = context
      first = git!(source, ["rev-parse", "main"])
      git!(source, ["push", "--quiet", "origin", "main:refs/heads/old"])
      git!(source, ["fetch", "--quiet", "origin"])
      assert :ok = Copy.refresh(source, path)
      assert git!(path, ["rev-parse", "origin/old"]) == first

      commit!(source, "more.txt", "more\n", "second")
      git!(source, ["tag", "v2"])
      git!(source, ["push", "--quiet", "origin", "main", "v2", ":refs/heads/old"])
      git!(source, ["fetch", "--quiet", "--prune", "origin"])

      assert :ok = Copy.refresh(source, path)
      assert git!(path, ["rev-parse", "origin/main"]) == git!(source, ["rev-parse", "main"])
      assert git!(path, ["tag"]) == "v1\nv2"
      assert {_, 1} = git(path, ["rev-parse", "--verify", "--quiet", "origin/old"])
      # The task's own branch is as it was.
      assert git!(path, ["rev-parse", "task"]) == first
    end

    test "is not stopped by what the task wrote in its settings", context do
      %{source: source, path: path, base: base} = context
      marker = Path.join(base, "ran")

      File.write!(Path.join(path, ".git/config"), """
      [core]
      \tfsmonitor = "touch #{marker}; false"
      \tsshCommand = touch #{marker}
      [remote "origin"]
      \turl = #{context.remote}
      \tuploadpack = touch #{marker}
      """)

      commit!(source, "more.txt", "more\n", "second")
      git!(source, ["push", "--quiet", "origin", "main"])

      assert :ok = Copy.refresh(source, path)
      assert git!(path, ["rev-parse", "origin/main"]) == git!(source, ["rev-parse", "main"])
      refute File.exists?(marker)
    end
  end

  describe "snapshot/3" do
    setup context do
      :ok = Copy.create(context.source, context.path, "task", "refs/remotes/origin/main")
    end

    test "takes the task's commits into the listed checkout's branch", context do
      %{source: source, path: path} = context
      commit!(path, "work.txt", "done\n", "the task's work")
      id = git!(path, ["rev-parse", "task"])

      assert {:ok, ^id} = Copy.snapshot(source, path, "task")
      assert git!(source, ["rev-parse", "refs/heads/task"]) == id
      assert git!(source, ["show", "task:work.txt"]) == "done"

      # What the task does afterwards changes nothing there.
      commit!(path, "work.txt", "changed\n", "later")
      assert git!(source, ["rev-parse", "refs/heads/task"]) == id

      # And nothing but its branch came across.
      git!(path, ["branch", "other"])
      later = git!(path, ["rev-parse", "task"])
      assert {:ok, ^later} = Copy.snapshot(source, path, "task")
      assert {_, 1} = git(source, ["rev-parse", "--verify", "--quiet", "refs/heads/other"])
    end

    test "copies nothing for a branch the remote already has", context do
      %{source: source, path: path} = context
      id = git!(path, ["rev-parse", "task"])
      assert {:ok, ^id} = Copy.snapshot(source, path, "task")
      assert {_, 1} = git(source, ["rev-parse", "--verify", "--quiet", "refs/heads/task"])
    end

    test "runs nothing the task's repository names", context do
      %{source: source, path: path, base: base} = context
      marker = Path.join(base, "ran")
      commit!(path, "work.txt", "done\n", "the task's work")

      File.mkdir_p!(Path.join(path, ".git/hooks"))

      for hook <- ~w(pre-push reference-transaction post-checkout) do
        file = Path.join(path, ".git/hooks/#{hook}")
        File.write!(file, "#!/bin/sh\ntouch #{marker}\n")
        File.chmod!(file, 0o755)
      end

      File.write!(Path.join(path, ".git/config"), """
      [core]
      \tfsmonitor = "touch #{marker}; false"
      \thooksPath = #{Path.join(path, ".git/hooks")}
      [uploadpack]
      \tpackObjectsHook = touch #{marker}
      """)

      assert {:ok, _id} = Copy.snapshot(source, path, "task")
      refute File.exists?(marker)
    end

    test "refuses a branch whose history the task does not hold", context do
      %{source: source, path: path} = context
      git!(source, ["checkout", "--quiet", "-b", "private"])
      commit!(source, "secret.txt", "only here\n", "private work")
      git!(source, ["checkout", "--quiet", "main"])
      private = git!(source, ["rev-parse", "private"])

      # A commit that names the private one as its parent, in a
      # repository that says its history stops there.
      tree = git!(path, ["rev-parse", "task^{tree}"])

      text =
        "tree #{tree}\nparent #{private}\n" <>
          "author T <t@example.com> 1 +0000\ncommitter T <t@example.com> 1 +0000\n\nmine\n"

      file = Path.join(context.base, "commit")
      File.write!(file, text)
      made = git!(path, ["hash-object", "-t", "commit", "-w", file])
      git!(path, ["update-ref", "refs/heads/task", made])
      File.write!(Path.join(path, ".git/shallow"), made <> "\n")

      assert {:error, {:git, reason}} = Copy.snapshot(source, path, "task")
      assert reason =~ "the task's own repository"
      assert {_, 1} = git(source, ["rev-parse", "--verify", "--quiet", "refs/heads/task"])
    end

    test "says so when the branch is checked out in the listed checkout", context do
      %{source: source, path: path} = context
      commit!(path, "work.txt", "done\n", "the task's work")
      git!(source, ["checkout", "--quiet", "-b", "task"])

      assert {:error, {:git, reason}} = Copy.snapshot(source, path, "task")
      assert reason =~ "checked out in the listed checkout"
    end

    test "fails for a repository that has lost its branch", context do
      %{source: source, path: path} = context
      git!(path, ["checkout", "--quiet", "--detach"])
      git!(path, ["branch", "-D", "task"])
      assert {:error, {:git, _reason}} = Copy.snapshot(source, path, "task")
    end
  end

  describe "unsaved/3" do
    setup context do
      :ok = Copy.create(context.source, context.path, "task", "refs/remotes/origin/main")
    end

    test "lists files not committed and counts commits no remote has", context do
      %{source: source, path: path} = context

      assert {:ok, %{uncommitted: [], unpushed: 0, remote?: true}} =
               Copy.unsaved(source, path, "task")

      commit!(path, "work.txt", "done\n", "the task's work")
      File.write!(Path.join(path, "loose.txt"), "x\n")

      assert {:ok, %{uncommitted: ["loose.txt"], unpushed: 1, remote?: true}} =
               Copy.unsaved(source, path, "task")
    end
  end

  defp commit!(dir, file, text, message) do
    File.write!(Path.join(dir, file), text)
    git!(dir, ["add", file])
    git!(dir, ["commit", "--quiet", "-m", message])
  end

  defp git!(dir, args) do
    {output, 0} = git(dir, args)
    String.trim(output)
  end

  defp git(dir, args) do
    System.cmd("git", args,
      cd: dir,
      stderr_to_stdout: true,
      env: [
        {"GIT_CONFIG_GLOBAL", "/dev/null"},
        {"GIT_CONFIG_NOSYSTEM", "1"},
        {"GIT_AUTHOR_NAME", "Test"},
        {"GIT_AUTHOR_EMAIL", "test@example.com"},
        {"GIT_COMMITTER_NAME", "Test"},
        {"GIT_COMMITTER_EMAIL", "test@example.com"}
      ]
    )
  end
end
