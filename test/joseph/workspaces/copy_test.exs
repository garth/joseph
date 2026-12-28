defmodule Joseph.Workspaces.CopyTest do
  # A sandboxed task's own repository, on real git repositories in the
  # temporary directory: a listed checkout with a bare repository for its
  # remote, and the task's repository made from it.
  use ExUnit.Case, async: false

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

    test "brings no tag before the server has seen the remote's", context do
      %{source: source, path: path} = context

      for ref <- lines(git!(source, ["for-each-ref", "--format=%(refname)", "refs/joseph"])),
          do: git!(source, ["update-ref", "-d", ref])

      assert :ok = Copy.create(source, path, "task", "refs/remotes/origin/main")
      assert git!(path, ["tag"]) == ""
      assert git!(path, ["rev-parse", "origin/main"]) == git!(source, ["rev-parse", "main"])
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

  describe "uncommitted/1 and left_behind/3" do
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

    test "count commits on another branch, in the stash and on none", context do
      %{source: source, path: path} = context
      commit!(path, "work.txt", "done\n", "the task's work")
      assert Copy.left_behind(source, path, "task") == {:ok, 0}

      git!(path, ["checkout", "--quiet", "-b", "aside"])
      commit!(path, "aside.txt", "x\n", "aside")
      assert Copy.left_behind(source, path, "task") == {:ok, 1}

      git!(path, ["checkout", "--quiet", "--detach"])
      git!(path, ["branch", "--quiet", "-D", "aside"])
      assert Copy.left_behind(source, path, "task") == {:ok, 1}

      git!(path, ["checkout", "--quiet", "task"])
      assert Copy.left_behind(source, path, "task") == {:ok, 0}
      File.write!(Path.join(path, "work.txt"), "changed\n")
      git!(path, ["stash", "push", "--quiet"])
      assert {:ok, stashed} = Copy.left_behind(source, path, "task")
      assert stashed > 0
    end

    test "leave out a tag of the remote's that is on no branch", context do
      %{source: source, path: path} = context
      git!(source, ["checkout", "--quiet", "--detach"])
      commit!(source, "old.txt", "x\n", "a release")
      git!(source, ["tag", "v0"])
      git!(source, ["push", "--quiet", "origin", "v0"])
      git!(source, ["checkout", "--quiet", "main"])
      look!(source)
      assert :ok = Copy.refresh(source, path)
      assert git!(path, ["tag"]) == "v0\nv1"
      assert Copy.left_behind(source, path, "task") == {:ok, 0}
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
