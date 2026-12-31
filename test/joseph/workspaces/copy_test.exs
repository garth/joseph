defmodule Joseph.Workspaces.CopyTest do
  # A sandboxed task's own repository, on real git repositories in the
  # temporary directory: a listed checkout with a bare repository for its
  # remote, and the task's repository made from it.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Joseph.Workspaces.{Copy, Git}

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

    look!(source)
    %{base: base, source: source, remote: remote, path: path}
  end

  defp look!(source), do: assert(:ok = Git.look(source, "origin"))

  # The mark a look leaves, for an address that no test can reach.
  defp observed!(source) do
    hash = :crypto.hash(:sha256, git!(source, ["remote", "get-url", "origin"]))
    name = "refs/joseph/observed/origin/" <> Base.encode16(hash, case: :lower)
    git!(source, ["update-ref", name, git!(source, ["rev-parse", "main"])])
    assert Git.observed?(source, "origin")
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

    # Git allows a space of another kind at either end of a name, and
    # Elixir's `String.trim/1` takes it off.
    test "keeps the whole of a branch's name", context do
      %{source: source, path: path} = context
      name = "\u00A0task\u00A0"
      assert :ok = Copy.create(source, path, name, "refs/remotes/origin/main")
      assert Copy.current_branch(path) == name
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

    test "names no remote whose address could hold a sign-in", context do
      %{source: source, base: base} = context

      for {url, given} <- [
            {"git@example.com:a/b.git", "git@example.com:a/b.git"},
            {"https://user:token@example.com/a/b.git", nil},
            {"file://user:token@example.com/a/b.git?token=x", nil}
          ] do
        git!(source, ["config", "remote.origin.url", url])
        observed!(source)
        path = Path.join(base, "copy-#{System.unique_integer([:positive])}")
        assert :ok = Copy.create(source, path, "task", "refs/remotes/origin/main")
        assert git!(path, ["config", "--default", "", "remote.origin.url"]) == given || ""
        refute File.read!(Path.join(path, ".git/config")) =~ "token"
      end
    end

    test "needs a sandbox for git", context do
      Application.delete_env(:joseph, :git_jail)
      assert {:error, {:git, reason}} = Copy.create(context.source, context.path, "task", "main")
      assert reason =~ "no sandbox for git"
      refute File.exists?(context.path)
    end
  end

  describe "create/4, for a checkout that has what the remote has not," do
    test "has no commit to start from when the default branch was never seen", context do
      %{source: source, path: path} = context
      commit!(source, "secret.txt", "only here\n", "private work")
      assert Copy.create(source, path, "task", nil) == {:error, :no_base}
      refute File.exists?(path)

      # With no remote there is nothing to tell apart.
      git!(source, ["remote", "remove", "origin"])
      assert :ok = Copy.create(source, path, "task", nil)
      assert File.exists?(Path.join(path, "secret.txt"))
    end

    test "leaves a tag of the checkout's own behind, on a commit the remote has too", context do
      %{source: source, path: path} = context
      git!(source, ["tag", "-a", "-m", "words nobody published", "note"])
      assert :ok = Copy.create(source, path, "task", "refs/remotes/origin/main")
      assert git!(path, ["tag"]) == "v1"
    end

    # What an ordinary fetch left in the checkout is not what the server saw.
    test "gives nothing before the server has seen the remote", context do
      %{source: source, path: path} = context

      for ref <- lines(git!(source, ["for-each-ref", "--format=%(refname)", "refs/joseph"])),
          do: git!(source, ["update-ref", "-d", ref])

      assert {:error, {:git, reason}} =
               Copy.create(source, path, "task", "refs/remotes/origin/main")

      assert reason =~ "has not seen"
      refute File.exists?(path)
      refute File.exists?(path <> ".given")
    end

    test "gives nothing of a remote that was seen and is empty", context do
      %{source: source, path: path, remote: remote} = context
      git!(source, ["update-ref", "refs/remotes/origin/secret", "main"])
      git!(remote, ["update-ref", "-d", "refs/heads/main"])
      git!(remote, ["update-ref", "-d", "refs/tags/v1"])
      look!(source)
      git!(source, ["branch", "task"])

      assert :ok = Copy.create(source, path, "task", nil)

      assert lines(git!(path, ["for-each-ref", "--format=%(refname)"])) ==
               ["refs/heads/task", "refs/joseph/start"]
    end

    test "counts a remote whose address changed as one it never saw", context do
      %{source: source, base: base, remote: remote} = context
      assert Git.observed?(source, "origin")
      git!(source, ["remote", "set-url", "origin", Path.join(base, "elsewhere.git")])
      refute Git.observed?(source, "origin")

      # Nor does the old address count again after a look at another.
      File.cp_r!(remote, Path.join(base, "elsewhere.git"))
      look!(source)
      assert Git.observed?(source, "origin")
      git!(source, ["remote", "set-url", "origin", remote])
      refute Git.observed?(source, "origin")
    end

    test "leaves a folder that was there before as it was", context do
      %{source: source, path: path} = context
      File.mkdir_p!(path)
      File.write!(Path.join(path, "draft.txt"), "somebody's\n")
      assert {:error, {:git, _}} = Copy.create(source, path, "task", "refs/remotes/origin/main")
      assert File.read!(Path.join(path, "draft.txt")) == "somebody's\n"
    end

    test "works from a listed checkout that is a worktree itself", context do
      %{source: source, path: path, base: base} = context
      linked = Path.join(base, "linked")
      git!(source, ["worktree", "add", "--quiet", "-b", "aside", linked])
      look!(linked)

      assert :ok = Copy.create(linked, path, "task", "refs/remotes/origin/main")
      commit!(path, "work.txt", "done\n", "the task's work")
      assert {:ok, id} = Copy.snapshot(linked, path, "task")
      assert :ok = Copy.record(linked, path, "task", id)
      assert git!(source, ["rev-parse", "refs/heads/task"]) == id
    end

    test "works from a listed checkout with SHA-256 names", context do
      %{base: base, path: path} = context
      source = Path.join(base, "long")
      remote = Path.join(base, "long.git")
      File.mkdir_p!(source)
      long = ["--object-format=sha256", "--initial-branch", "main"]
      git!(source, ["init", "--quiet" | long])
      git!(source, ["init", "--quiet", "--bare"] ++ long ++ [remote])
      commit!(source, "README.md", "hello\n", "first")
      git!(source, ["remote", "add", "origin", remote])
      git!(source, ["push", "--quiet", "origin", "main"])
      look!(source)

      assert :ok = Copy.create(source, path, "task", "refs/remotes/origin/main")
      commit!(path, "work.txt", "done\n", "the task's work")
      assert {:ok, id} = Copy.snapshot(source, path, "task")
      assert String.length(id) == 64
      assert :ok = Copy.record(source, path, "task", id)
      assert git!(source, ["rev-parse", "refs/heads/task"]) == id
    end
  end

  defp lines(text), do: String.split(text, "\n", trim: true)

  describe "refresh/2" do
    setup context do
      :ok = Copy.create(context.source, context.path, "task", "refs/remotes/origin/main")
    end

    test "brings new commits, new branches at old commits, and drops what went", context do
      %{source: source, path: path} = context
      first = git!(source, ["rev-parse", "main"])
      git!(source, ["push", "--quiet", "origin", "main:refs/heads/old"])
      look!(source)
      assert :ok = Copy.refresh(source, path)
      assert git!(path, ["rev-parse", "origin/old"]) == first

      commit!(source, "more.txt", "more\n", "second")
      git!(source, ["tag", "v2"])
      git!(source, ["push", "--quiet", "origin", "main", "v2", ":refs/heads/old"])
      look!(source)

      assert :ok = Copy.refresh(source, path)
      assert git!(path, ["rev-parse", "origin/main"]) == git!(source, ["rev-parse", "main"])
      assert git!(path, ["tag"]) == "v1\nv2"
      assert {_, 1} = git(path, ["rev-parse", "--verify", "--quiet", "origin/old"])
      # The task's own branch is as it was.
      assert git!(path, ["rev-parse", "task"]) == first
    end

    test "brings every name git allows, and one that takes the place of a folder of names",
         context do
      %{source: source, path: path} = context
      names = ["fix#12", "a+b", "naïve", "it's", "x,y", "a"]

      for name <- names,
          do: git!(source, ["push", "--quiet", "origin", "main:refs/heads/#{name}"])

      look!(source)
      assert :ok = Copy.refresh(source, path)
      for name <- names, do: assert(git!(path, ["rev-parse", "refs/remotes/origin/#{name}"]))

      git!(source, ["push", "--quiet", "origin", ":refs/heads/a", "main:refs/heads/a/b"])
      look!(source)
      assert :ok = Copy.refresh(source, path)
      assert git!(path, ["rev-parse", "origin/a/b"]) == git!(source, ["rev-parse", "main"])
      assert {_, 1} = git(path, ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/a"])
    end

    test "takes the last branch away when the remote has none left", context do
      %{source: source, path: path, remote: remote} = context
      git!(remote, ["update-ref", "-d", "refs/heads/main"])
      look!(source)
      assert :ok = Copy.refresh(source, path)
      assert git!(path, ["for-each-ref", "refs/remotes"]) == ""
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
      look!(source)

      assert :ok = Copy.refresh(source, path)
      assert git!(path, ["rev-parse", "origin/main"]) == git!(source, ["rev-parse", "main"])
      refute File.exists?(marker)
    end
  end

  describe "snapshot/3" do
    setup context do
      :ok = Copy.create(context.source, context.path, "task", "refs/remotes/origin/main")
    end

    test "takes the task's commits to a ref of the server's own", context do
      %{source: source, path: path} = context
      commit!(path, "work.txt", "done\n", "the task's work")
      id = git!(path, ["rev-parse", "task"])

      assert {:ok, ^id} = Copy.snapshot(source, path, "task")
      assert git!(source, ["rev-parse", "refs/joseph/taken/task/#{id}"]) == id
      assert git!(source, ["show", "#{id}:work.txt"]) == "done"
      # The checkout's own branches are as they were.
      assert {_, 1} = git(source, ["rev-parse", "--verify", "--quiet", "refs/heads/task"])

      # What the task does afterwards changes nothing there.
      commit!(path, "work.txt", "changed\n", "later")
      assert git!(source, ["rev-parse", "refs/joseph/taken/task/#{id}"]) == id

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

    test "fails for a repository that has lost its branch", context do
      %{source: source, path: path} = context
      git!(path, ["checkout", "--quiet", "--detach"])
      git!(path, ["branch", "-D", "task"])
      assert {:error, {:git, _reason}} = Copy.snapshot(source, path, "task")
    end
  end

  describe "record/4" do
    setup context do
      :ok = Copy.create(context.source, context.path, "task", "refs/remotes/origin/main")
    end

    defp take!(%{source: source, path: path}) do
      assert {:ok, id} = Copy.snapshot(source, path, "task")
      id
    end

    test "moves the listed checkout's branch forward to what was taken", context do
      %{source: source, path: path} = context
      commit!(path, "work.txt", "done\n", "the task's work")
      first = take!(context)
      assert :ok = Copy.record(source, path, "task", first)
      assert git!(source, ["rev-parse", "refs/heads/task"]) == first

      commit!(path, "work.txt", "more\n", "more of it")
      second = take!(context)
      assert :ok = Copy.record(source, path, "task", second)
      assert :ok = Copy.record(source, path, "task", second)
      assert git!(source, ["rev-parse", "refs/heads/task"]) == second
    end

    test "moves it to the commit it is given, whatever was taken since", context do
      %{source: source, path: path} = context
      commit!(path, "work.txt", "done\n", "the task's work")
      first = take!(context)
      git!(path, ["commit", "--quiet", "--amend", "-m", "written again"])
      second = take!(context)
      refute first == second

      assert :ok = Copy.record(source, path, "task", first)
      assert git!(source, ["rev-parse", "refs/heads/task"]) == first
      # Both are still there, the one that was written again too.
      for id <- [first, second],
          do: assert(git!(source, ["rev-parse", "refs/joseph/taken/task/#{id}"]) == id)
    end

    test "makes the branch for a commit the remote already has", context do
      %{source: source, path: path} = context
      id = take!(context)
      assert :ok = Copy.record(source, path, "task", id)
      assert git!(source, ["rev-parse", "refs/heads/task"]) == id
    end

    test "leaves a branch with commits the task lacks where it is", context do
      %{source: source, path: path} = context
      git!(source, ["checkout", "--quiet", "-b", "task"])
      commit!(source, "mine.txt", "the user's\n", "made in the checkout")
      git!(source, ["checkout", "--quiet", "main"])
      mine = git!(source, ["rev-parse", "task"])

      commit!(path, "work.txt", "done\n", "the task's work")
      id = take!(context)
      assert {:error, {:git, reason}} = Copy.record(source, path, "task", id)
      assert reason =~ "commits that the task's lacks"
      assert git!(source, ["rev-parse", "refs/heads/task"]) == mine
      assert git!(source, ["rev-parse", "refs/joseph/taken/task/#{id}"]) == id
    end

    test "keeps a branch that has the task's commits and more", context do
      %{source: source, path: path} = context
      git!(source, ["checkout", "--quiet", "-b", "task"])
      commit!(source, "mine.txt", "the user's\n", "made in the checkout")
      git!(source, ["checkout", "--quiet", "main"])
      mine = git!(source, ["rev-parse", "task"])
      id = take!(context)
      assert :ok = Copy.record(source, path, "task", id)
      assert git!(source, ["rev-parse", "refs/heads/task"]) == mine
    end

    test "says so when the branch is checked out in the listed checkout", context do
      %{source: source, path: path} = context
      commit!(path, "work.txt", "done\n", "the task's work")
      git!(source, ["checkout", "--quiet", "-b", "task"])
      id = take!(context)
      assert {:error, {:git, reason}} = Copy.record(source, path, "task", id)
      assert reason =~ "checked out in the listed checkout"
    end
  end

  describe "uncommitted/1" do
    setup context do
      :ok = Copy.create(context.source, context.path, "task", "refs/remotes/origin/main")
    end

    test "find a draft whatever the task's settings hide", %{path: path} do
      assert Copy.uncommitted(path) == {:ok, []}
      git!(path, ["config", "status.showUntrackedFiles", "no"])
      File.write!(Path.join(path, "draft.txt"), "x\n")
      assert Copy.uncommitted(path) == {:ok, ["draft.txt"]}

      File.mkdir_p!(Path.join(path, ".git/info"))
      File.write!(Path.join(path, ".git/info/exclude"), "draft.txt\n")
      assert Copy.uncommitted(path) == {:ok, ["draft.txt"]}

      excludes = Path.join(path, ".git/mine")
      File.write!(excludes, "draft.txt\n")
      git!(path, ["config", "core.excludesFile", excludes])
      assert Copy.uncommitted(path) == {:ok, ["draft.txt"]}
      File.rm!(Path.join(path, "draft.txt"))

      for {mark, unmark} <- [
            {"--assume-unchanged", "--no-assume-unchanged"},
            {"--skip-worktree", "--no-skip-worktree"}
          ] do
        git!(path, ["update-index", mark, "README.md"])
        File.write!(Path.join(path, "README.md"), "changed\n")
        assert Copy.uncommitted(path) == {:ok, ["README.md"]}
        File.write!(Path.join(path, "README.md"), "hello\n")
        git!(path, ["update-index", unmark, "README.md"])
      end

      assert Copy.uncommitted(path) == {:ok, []}
    end

    test "find changes in a submodule that the settings ignore", context do
      %{path: path, remote: remote} = context
      allow = ["-c", "protocol.file.allow=always"]
      git!(path, allow ++ ["submodule", "--quiet", "add", remote, "part"])
      git!(path, ["commit", "--quiet", "-m", "a part"])
      git!(path, ["config", "submodule.part.ignore", "all"])
      git!(path, ["config", "diff.ignoreSubmodules", "all"])
      File.write!(Path.join(path, "part/draft.txt"), "x\n")
      assert {:ok, [_ | _]} = Copy.uncommitted(path)
    end
  end

  describe "settled/3" do
    setup context do
      :ok = Copy.create(context.source, context.path, "task", "refs/remotes/origin/main")
      commit!(context.path, "work.txt", "done\n", "the task's work")
      :ok
    end

    defp kept(%{source: source, path: path}) do
      assert {:kept, {:git, reason}} = Copy.settled(source, path, "task")
      reason
    end

    test "is so once the branch is all there is, and its commit is held", context do
      %{source: source, path: path} = context
      File.write!(Path.join(path, ".gitignore"), "built/\n")
      git!(path, ["add", ".gitignore"])
      git!(path, ["commit", "--quiet", "-m", "ignore"])
      File.mkdir_p!(Path.join(path, "built"))
      File.write!(Path.join(path, "built/x"), "x")
      id = git!(path, ["rev-parse", "task"])

      assert {:ok, ^id} = Copy.settled(source, path, "task")
      assert git!(source, ["rev-parse", "refs/joseph/taken/task/#{id}"]) == id
      # Git's own clean-up and an ordinary look round change nothing.
      git!(path, ["gc", "--quiet"])
      git!(path, ["config", "branch.task.remote", "origin"])
      git!(path, ["config", "user.name", "T"])
      assert {:ok, ^id} = Copy.settled(source, path, "task")
    end

    test "is so when the remote's own branches and tags have moved on", context do
      %{source: source, path: path} = context
      git!(source, ["checkout", "--quiet", "--detach"])
      commit!(source, "old.txt", "x\n", "a release")
      git!(source, ["tag", "v0"])
      git!(source, ["push", "--quiet", "origin", "v0", "HEAD:refs/heads/rebased"])
      look!(source)
      assert :ok = Copy.refresh(source, path)
      assert {:ok, _} = Copy.settled(source, path, "task")

      git!(source, ["commit", "--quiet", "--amend", "-m", "written again"])
      git!(source, ["push", "--quiet", "--force", "origin", "HEAD:refs/heads/rebased"])
      git!(source, ["push", "--quiet", "origin", ":v0"])
      look!(source)
      assert :ok = Copy.refresh(source, path)
      assert {:ok, _} = Copy.settled(source, path, "task")
    end

    # What git and an agent leave behind in ordinary use.
    test "is so after ordinary work with git", context do
      %{source: source, path: path} = context
      File.write!(Path.join(path, ".git/opencode"), git!(path, ["rev-parse", "HEAD"]))
      File.write!(Path.join(path, "work.txt"), "more\n")
      git!(path, ["diff"])
      git!(path, ["commit", "--quiet", "-a", "-m", "more\n\n#5 is what it is for"])
      git!(path, ["checkout", "--quiet", "-b", "aside"])
      git!(path, ["checkout", "--quiet", "task"])
      git!(path, ["branch", "--quiet", "-d", "aside"])
      git!(path, ["rm", "--quiet", "work.txt"])
      git!(path, ["reset", "--quiet", "--hard"])
      git!(path, ["merge", "--quiet", "origin/main"])
      git!(path, ["config", "remote.origin.gh-resolved", "base"])
      git!(path, ["config", "core.hooksPath", ".githooks"])
      File.mkdir_p!(Path.join(path, ".git/info"))
      File.write!(Path.join(path, ".git/info/exclude"), "/built\n*.log\n")
      assert :ok = Copy.refresh(source, path)
      assert {:ok, _} = Copy.settled(source, path, "task")

      for args <- [["pack-refs", "--all"], ["repack", "--quiet", "-a", "-d"], ["gc", "--quiet"]] do
        git!(path, args)
        assert {:ok, _} = Copy.settled(source, path, "task")
      end
    end

    # Each is a place where work can be that no branch of the task's leads
    # to, or a way for the repository to hide it.
    for {name, args} <- [
          {"another branch, on a commit that is safe", ["branch", "aside"]},
          {"a tag", ["tag", "mine"]},
          {"a tag with words of its own", ["tag", "-a", "-m", "words", "mine"]},
          {"a remote-tracking ref of its own making",
           ["update-ref", "refs/remotes/origin/task", "HEAD"]},
          {"a moved remote-tracking ref", ["update-ref", "refs/remotes/origin/main", "HEAD"]},
          {"a moved start", ["update-ref", "refs/joseph/start", "HEAD"]},
          {"a note", ["notes", "add", "-m", "words"]},
          {"an amended commit", ["commit", "--quiet", "--amend", "-m", "again"]},
          {"an extra worktree", ["worktree", "add", "--quiet", "--detach", "../aside"]},
          {"a description of the branch", ["config", "branch.task.description", "words"]},
          {"a filter that hides changes", ["config", "filter.x.clean", "true"]},
          {"a setting that hides a file's new mode", ["config", "core.fileMode", "false"]},
          {"a setting that hides a file named like another",
           ["config", "core.ignoreCase", "true"]},
          {"a work tree elsewhere", ["config", "core.worktree", "/var/empty"]},
          {"no branch checked out", ["checkout", "--quiet", "--detach"]}
        ] do
      test "keeps #{name}", context do
        assert {:ok, _} = Copy.settled(context.source, context.path, "task")
        git!(context.path, unquote(args))
        kept(context)
      end
    end

    test "keeps a stash, and what is left of one that was dropped", context do
      %{path: path} = context
      File.write!(Path.join(path, "work.txt"), "changed\n")
      git!(path, ["stash", "push", "--quiet"])
      assert kept(context) =~ "refs/stash"
      git!(path, ["stash", "drop", "--quiet"])
      assert kept(context) =~ "on no branch"
    end

    test "keeps a merge that is half done", context do
      %{path: path} = context
      git!(path, ["merge", "--quiet", "--no-ff", "--no-commit", "-s", "ours", "origin/main~0"])
      File.write!(Path.join(path, ".git/MERGE_HEAD"), git!(path, ["rev-parse", "HEAD"]) <> "\n")
      assert kept(context) =~ "MERGE_HEAD"
    end

    test "keeps text that was staged and then changed or taken back", context do
      %{path: path} = context
      File.write!(Path.join(path, "idea.txt"), "only ever staged\n")
      git!(path, ["add", "idea.txt"])
      id = git!(path, ["rev-parse", ":idea.txt"])
      git!(path, ["rm", "--quiet", "--force", "idea.txt"])
      assert Copy.uncommitted(path) == {:ok, []}
      assert kept(context) =~ "file " <> id
    end

    # A name that git uses says nothing of what is in the file.
    for {name, text} <- [
          {"opencode", "words of the task's\n"},
          {"opencode/draft", "x\n"},
          {"info/draft", "x\n"},
          {"info/exclude", "# words of the task's\n"},
          {"description", "words of the task's\n"},
          {"branches/draft", "x\n"},
          {"logs/draft", "x\n"},
          {"logs/refs/heads/task", "words of the task's\n"},
          {"refs/draft", "words of the task's\n"},
          {"refs/heads/task.old", "words of the task's\n"},
          {"objects/draft", "x\n"},
          {"objects/pack/pack-1234.pack", "words of the task's\n"},
          {"objects/info/packs", "words of the task's\n"},
          {"ORIG_HEAD", "words of the task's\n"},
          {"FETCH_HEAD", "words of the task's\n"},
          {"COMMIT_EDITMSG", "a message no commit has\n"},
          {"config", "# words of the task's\n"},
          {"packed-refs", "# words of the task's\n"}
        ] do
      test "keeps words in its git folder's #{name}", context do
        assert {:ok, _} = Copy.settled(context.source, context.path, "task")
        file = Path.join([context.path, ".git", unquote(name)])
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, unquote(text), [:append])
        assert kept(context) =~ unquote(name)
      end
    end

    test "keeps a link in its git folder, and does not follow it", context do
      %{path: path, base: base} = context
      info = Path.join(base, "elsewhere")
      File.mkdir_p!(info)
      File.write!(Path.join(info, "exclude"), "")
      File.rm_rf!(Path.join(path, ".git/info"))
      File.ln_s!(info, Path.join(path, ".git/info"))
      assert kept(context) =~ "info"
    end

    test "does not follow a link on the way to a submodule", context do
      %{source: source, path: path, base: base} = context
      id = git!(path, ["rev-parse", "HEAD"])
      git!(path, ["update-index", "--add", "--cacheinfo", "160000,#{id},parts/one"])
      git!(path, ["commit", "--quiet", "-m", "a part"])
      # Where it leads there is nothing, which is what an unfilled one has.
      File.mkdir_p!(Path.join(base, "elsewhere"))
      File.ln_s!(Path.join(base, "elsewhere"), Path.join(path, "parts"))
      assert {"submodules", ["parts/one"]} in Copy.look(source, path, "task").lost
    end

    test "keeps hooks and anything else in its git folder that git did not put there", context do
      %{path: path} = context
      File.write!(Path.join(path, ".git/draft"), "x\n")
      assert kept(context) =~ "draft"
    end

    test "keeps a tag of the task's that has the name of a new one of the remote's", context do
      %{source: source, path: path} = context
      git!(path, ["tag", "-a", "-m", "the task's words", "v2"])
      mine = git!(path, ["rev-parse", "v2"])
      git!(source, ["tag", "v2"])
      git!(source, ["push", "--quiet", "origin", "v2"])
      look!(source)
      assert :ok = Copy.refresh(source, path)
      assert git!(path, ["rev-parse", "v2"]) == mine
      assert kept(context) =~ "refs/tags/v2"
    end

    test "keeps a submodule that was filled, clean or not", context do
      %{path: path, remote: remote} = context
      allow = ["-c", "protocol.file.allow=always"]
      git!(path, allow ++ ["submodule", "--quiet", "add", remote, "part"])
      git!(path, ["commit", "--quiet", "-m", "a part"])
      part = Path.join(path, "part")
      commit!(part, "only.txt", "here\n", "in the part alone")
      git!(path, ["add", "part"])
      git!(path, ["commit", "--quiet", "-m", "the part's new commit"])
      assert Copy.uncommitted(path) == {:ok, []}
      kept(context)
    end

    # A repository in the folder that no `.gitmodules` names, with its git
    # folder in it: git shows one commit of it and nothing of the rest.
    test "keeps a repository inside it that was committed as one", context do
      %{path: path} = context
      part = Path.join(path, "part")
      File.mkdir_p!(part)
      git!(part, ["init", "--quiet"])
      commit!(part, "only.txt", "here\n", "in the part alone")
      git!(path, ["-c", "advice.addEmbeddedRepo=false", "add", "part"])
      git!(path, ["commit", "--quiet", "-m", "a part"])
      assert Copy.uncommitted(path) == {:ok, []}
      kept(context)
    end

    test "keeps everything when the server's record of what it gave is lost", context do
      %{path: path} = context
      File.rm!(path <> ".given")
      kept(context)
    end
  end

  describe "snapshot/3 while the task still works" do
    test "takes nothing when the branch moves while it is taken", context do
      %{base: base, source: source, path: path} = context
      :ok = Copy.create(source, path, "task", "refs/remotes/origin/main")
      commit!(path, "work.txt", "done\n", "the task's work")
      first = git!(path, ["rev-parse", "task"])
      commit!(path, "late.txt", "x\n", "made meanwhile")
      late = git!(path, ["rev-parse", "task"])
      git!(path, ["reset", "--quiet", "--hard", first])

      # Moves the branch at the moment git is told to carry it.
      jail = Path.join(base, "jail")

      File.write!(jail, """
      #!/bin/sh
      case " $* " in *" bundle "*) echo #{late} > '#{path}/.git/refs/heads/task';; esac
      exec '#{System.find_executable("bwrap")}' "$@"
      """)

      File.chmod!(jail, 0o755)
      Application.put_env(:joseph, :git_jail, jail)
      assert {:error, {:git, reason}} = Copy.snapshot(source, path, "task")
      assert reason =~ "another commit while the server took it"
      for id <- [first, late], do: refute(match?({_, 0}, git(source, ["cat-file", "-e", id])))
      assert {:ok, ^late} = Copy.snapshot(source, path, "task")
    end
  end

  describe "delete/2" do
    setup context do
      path = Path.join([Copy.root(), "app", Path.basename(context.base)])
      File.mkdir_p!(path)
      File.write!(Path.join(path, "work.txt"), "x\n")
      File.write!(path <> ".given", "")
      on_exit(fn -> File.rm_rf!(Copy.root()) end)
      %{path: path}
    end

    test "looks again where nobody else can write, and then deletes", %{path: path} do
      test = self()

      assert :ok =
               Copy.delete(path, fn at ->
                 send(test, {:looked, at, File.exists?(path), File.ls!(at)})
                 {:ok, nil}
               end)

      assert_received {:looked, ^path, true, ["work.txt"]}
      assert_received {:looked, aside, false, ["work.txt"]}
      for gone <- [path, path <> ".given", aside], do: refute(File.exists?(gone))
    end

    test "puts it back when something was written after the first look", %{path: path} do
      check = fn at ->
        case File.ls!(at) do
          ["work.txt"] ->
            File.write!(Path.join(at, "late.txt"), "x\n")
            {:ok, nil}

          names ->
            {:kept, Enum.sort(names)}
        end
      end

      assert {:kept, ["late.txt", "work.txt"]} = Copy.delete(path, check)
      assert Enum.sort(File.ls!(path)) == ["late.txt", "work.txt"]
      assert File.exists?(path <> ".given")
    end

    test "says so when the deletion stopped half way", %{path: path} do
      # The folder it was moved to is shut, so only what is in it can go.
      shut = Path.join([Copy.root(), ".removing", "app"])
      on_exit(fn -> File.chmod(shut, 0o700) end)

      check = fn at ->
        if at != path, do: File.chmod!(shut, 0o500)
        {:ok, nil}
      end

      assert {:kept, {:partly_removed, :eacces}} = Copy.delete(path, check)
      assert File.ls!(Path.join(shut, Path.basename(path))) == []
    end

    test "says in the log when its record could not be deleted with it", %{path: path} do
      File.rm!(path <> ".given")
      File.mkdir!(path <> ".given")
      log = capture_log(fn -> assert :ok = Copy.delete(path, fn _ -> {:ok, nil} end) end)
      refute File.exists?(path)
      assert log =~ "could not delete"
      assert log =~ Path.basename(path) <> ".given"
    end

    test "puts it back after the server stopped in the middle", %{path: path} do
      stopped = fn at -> if at == path, do: {:ok, nil}, else: Process.exit(self(), :kill) end
      {pid, ref} = spawn_monitor(fn -> Copy.delete(path, stopped) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
      refute File.exists?(path)
      assert :ok = Copy.put_back(path)
      assert File.ls!(path) == ["work.txt"]
      assert File.exists?(path <> ".given")
    end

    test "puts it back when the folder it was in is gone, or says that it could not", context do
      %{path: path} = context
      parent = Path.dirname(path)
      stopped = fn at -> if at == path, do: {:ok, nil}, else: Process.exit(self(), :kill) end
      {pid, ref} = spawn_monitor(fn -> Copy.delete(path, stopped) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
      File.rmdir!(parent)

      # Nothing can be made in the folder of them all.
      File.chmod!(Copy.root(), 0o500)
      put_back = Copy.put_back(path)
      File.chmod!(Copy.root(), 0o700)
      assert {:error, {:git, reason}} = put_back
      assert reason =~ "could not be put back"

      assert :ok = Copy.put_back(path)
      assert File.ls!(path) == ["work.txt"]
      assert File.exists?(path <> ".given")
    end

    test "says so when it cannot tell whether one was moved aside", %{path: path} do
      aside = Path.join([Copy.root(), ".removing", "app"])
      File.mkdir_p!(aside)
      File.rename!(path, Path.join(aside, Path.basename(path)))
      File.chmod!(aside, 0o000)
      on_exit(fn -> File.chmod(aside, 0o700) end)
      put_back = Copy.put_back(path)
      File.chmod!(aside, 0o700)
      assert {:error, {:git, reason}} = put_back
      assert reason =~ "could not be put back"
      assert :ok = Copy.put_back(path)
      assert File.ls!(path) == ["work.txt"]
    end

    test "deletes folders that are read-only, and changes nothing that a link leads to",
         context do
      %{path: path, base: base} = context
      outside = Path.join(base, "outside")

      for dir <- [outside, Path.join(path, "cache/deep"), Path.join(path, "sealed")] do
        File.mkdir_p!(dir)
        File.write!(Path.join(dir, "kept.txt"), "x\n")
      end

      File.ln_s!(outside, Path.join(path, "cache/link"))
      :ok = :file.make_dir(Path.join(path, "cache/deep") <> <<"/", 0xFF>>)

      read_only = [outside, "cache/deep", "cache", "sealed", ""]
      for dir <- read_only, do: File.chmod!(Path.expand(dir, path), 0o555)
      File.chmod!(Path.join(path, "sealed"), 0o000)

      on_exit(fn ->
        File.chmod(outside, 0o755)
        System.cmd("chmod", ["-R", "u+rwX", Copy.root()], stderr_to_stdout: true)
      end)

      assert :ok = Copy.delete(path, fn at -> {:ok, Copy.state(at)} end)
      refute File.exists?(path)
      assert File.ls!(outside) == ["kept.txt"]
      assert Bitwise.band(File.stat!(outside).mode, 0o777) == 0o555
    end

    test "leaves it while a program works in it, has a file open or has it mounted", context do
      %{path: path} = context
      bwrap = System.find_executable("bwrap")

      for command <- [
            "cd '#{path}' && echo up && exec cat",
            "exec 5>'#{path}/work.txt' && echo up && exec cat",
            "exec '#{bwrap}' --bind / / --dev /dev --bind '#{path}' '#{path}' " <>
              "sh -c 'echo up && exec cat'"
          ] do
        port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, args: ["-c", command]])
        assert_receive {^port, {:data, "up\n"}}, 5_000
        assert {:kept, {:git, reason}} = Copy.delete(path, fn _ -> {:ok, nil} end)
        assert reason =~ "still has its folder open"
        assert File.exists?(Path.join(path, "work.txt"))
        Port.close(port)
        refute open_soon?(path)
      end

      assert :ok = Copy.delete(path, fn _ -> {:ok, nil} end)
    end

    defp open_soon?(path, tries \\ 100) do
      cond do
        !Copy.open?(path) -> false
        tries == 0 -> true
        true -> Process.sleep(20) && open_soon?(path, tries - 1)
      end
    end
  end

  describe "look/3" do
    setup %{source: source, path: path} do
      :ok = Copy.create(source, path, "task", "refs/remotes/origin/main")
      commit!(path, "work.txt", "done\n", "the task's work")
      git!(path, ["checkout", "--quiet", "-b", "other"])
      commit!(path, "other.txt", "one\n", "on another branch")
      git!(path, ["tag", "mine"])
      File.write!(Path.join(path, "other.txt"), "two\n")
      git!(path, ["stash", "--quiet"])
      commit!(path, "other.txt", "three\n", "before the amend")
      git!(path, ["commit", "--quiet", "--amend", "-m", "after it"])
      git!(path, ["checkout", "--quiet", "task"])
      :ok
    end

    defp lists?(%{lost: lost, unread: unread}, texts) do
      all = Enum.map(lost, fn {what, names} -> Enum.join([what | names], "\n") end) ++ unread
      Enum.all?(texts, &(Enum.join(all, "\n") =~ &1))
    end

    defp loose(%{lost: lost}) do
      Enum.find_value(lost, [], fn {what, names} -> what =~ "on no branch" && names end)
    end

    test "names every ref and loose commit when the task's branch is gone", context do
      %{source: source, path: path} = context
      old = git!(path, ["rev-parse", "other@{1}"])
      git!(path, ["branch", "-m", "task", "renamed"])
      look = Copy.look(source, path, "task")
      assert %{id: nil, unread: []} = look
      assert loose(look) == ["commit #{old} before the amend"]

      assert lists?(look, [
               "the task's branch is not in it any more",
               "refs/heads/other\nrefs/heads/renamed\nrefs/stash\nrefs/tags/mine"
             ])

      commit!(path, "late.txt", "x\n", "on the renamed branch alone")
      commit!(path, "later.txt", "x\n", "and one more")
      git!(path, ["checkout", "--quiet", "other"])
      git!(path, ["branch", "-D", "renamed"])
      look = Copy.look(source, path, "task")
      assert %{id: nil, unread: []} = look
      # The one that nothing leads to, and the one that it alone leads to.
      assert [_, _, _] = loose(look)
      assert lists?(look, ["before the amend", "on the renamed branch alone", "and one more"])

      assert lists?(look, ["refs/heads/other\nrefs/stash\nrefs/tags/mine"])
    end

    test "says when something could not be read, and still names the rest", context do
      %{source: source, path: path} = context
      rest = ["refs/heads/other", "refs/stash", "refs/tags/mine"]

      # The server's own record of what it gave.
      File.rename!(path <> ".given", path <> ".aside")
      File.mkdir!(path <> ".given")
      look = Copy.look(source, path, "task")
      assert [_ | _] = look.unread
      assert lists?(look, ["its record could not be read", "refs/heads/other"])
      assert [_] = loose(look)
      File.rmdir!(path <> ".given")
      File.rename!(path <> ".aside", path <> ".given")

      # A folder that lists its names and opens none of them, and one that
      # does not open at all.
      for mode <- [0o000, 0o400] do
        hidden = Path.join(path, "hidden")
        File.mkdir_p!(hidden)
        File.write!(Path.join(hidden, "a.txt"), "x\n")
        File.chmod!(hidden, mode)
        look = Copy.look(source, path, "task")
        File.chmod!(hidden, 0o755)
        assert [_ | _] = look.unread
        assert lists?(look, ["the server cannot open: hidden" | rest])
      end

      File.rm_rf!(Path.join(path, "hidden"))
      assert Copy.look(source, path, "task").unread == []

      # Refs that git does not read.
      File.write!(Path.join(path, ".git/packed-refs"), "not a list of refs\n")
      look = Copy.look(source, path, "task")
      assert %{id: nil, unread: [_ | _]} = look
      assert lists?(look, ["could not list the branches, tags and stashes"])
    end

    test "keeps the files one of git's answers gave when another fails", context do
      %{source: source, path: path} = context
      File.write!(Path.join(path, "draft.txt"), "x\n")
      # `git status` needs the commit that HEAD names, and `ls-files` does not.
      File.write!(Path.join(path, ".git/refs/heads/task"), String.duplicate("1", 40) <> "\n")
      look = Copy.look(source, path, "task")
      assert [_ | _] = look.unread
      assert {"changes that are not committed", ["draft.txt"]} in look.lost
    end

    test "names all of what would be lost, and says when that is too much to list", context do
      %{source: source, path: path} = context
      names = for n <- 1..1000, do: "f#{String.pad_leading("#{n}", 4, "0")}"
      for name <- names, do: File.write!(Path.join(path, name), "")
      look = Copy.look(source, path, "task")
      assert {"changes that are not committed", names} in look.lost
      assert look.unread == []
      File.write!(Path.join(path, "g"), "")
      assert [more] = Copy.look(source, path, "task").unread
      assert more =~ "1 more than are listed"
    end
  end

  describe "unsaved/3" do
    setup context do
      :ok = Copy.create(context.source, context.path, "task", "refs/remotes/origin/main")
    end

    test "does not take the task's word for what the remote has", context do
      %{source: source, path: path} = context
      commit!(path, "work.txt", "done\n", "the task's work")
      git!(path, ["update-ref", "refs/remotes/origin/task", "task"])
      assert {:ok, %{unpushed: 1}} = Copy.unsaved(source, path, "task")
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
