defmodule Joseph.Workspaces.OwnRepositoryTest do
  # The workspace of a sandboxed task on a repository: a repository of the
  # task's own, where a task outside the sandbox gets a worktree as it
  # always has.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.{SandboxHelpers, Sessions, Tasks, Workspaces}
  alias Joseph.Workspaces.{Copy, Workspace}

  @moduletag :bwrap
  @moduletag skip: !SandboxHelpers.usable?() && "bubblewrap cannot make a sandbox here"

  setup do
    base = Path.join(System.tmp_dir!(), "joseph-test/own-#{System.unique_integer([:positive])}")
    source = Path.join(base, "source")
    remote = Path.join(base, "remote.git")
    File.mkdir_p!(source)

    git!(base, ["init", "--quiet", "--bare", "--initial-branch", "main", "remote.git"])
    git!(source, ["init", "--quiet", "--initial-branch", "main"])
    commit!(source, "a.txt", "one\n", "first")
    git!(source, ["remote", "add", "origin", remote])
    git!(source, ["push", "--quiet", "-u", "origin", "main"])

    jail = Application.get_env(:joseph, :git_jail)
    Application.put_env(:joseph, :git_jail, SandboxHelpers.bwrap())
    Application.put_env(:joseph, :repos, %{"app" => source})
    Application.put_env(:joseph, :git_push_local, true)

    on_exit(fn ->
      if jail,
        do: Application.put_env(:joseph, :git_jail, jail),
        else: Application.delete_env(:joseph, :git_jail)

      Application.delete_env(:joseph, :repos)
      Application.delete_env(:joseph, :git_push_local)
      Application.delete_env(:joseph, Fake)
      File.rm_rf!(base)
      File.rm_rf!(Path.join(Joseph.Paths.get(:workspaces), "app"))
      File.rm_rf!(Copy.root())
    end)

    %{base: base, source: source, remote: remote}
  end

  defp git(dir, args) do
    System.cmd(
      "git",
      ["-C", dir, "-c", "user.name=Test", "-c", "user.email=test@example.com" | args],
      stderr_to_stdout: true
    )
  end

  defp git!(dir, args) do
    {output, status} = git(dir, args)
    assert status == 0, "git #{Enum.join(args, " ")}: #{output}"
    String.trim(output)
  end

  defp commit!(dir, name, text, subject) do
    File.write!(Path.join(dir, name), text)
    git!(dir, ["add", name])
    git!(dir, ["commit", "--quiet", "-m", subject])
  end

  defp own(branch),
    do: Workspaces.create(%{type: "repo", repo: "app", branch: branch}, sandbox: true)

  defp worktree(branch), do: Workspaces.create(%{type: "repo", repo: "app", branch: branch})

  defp registered(source), do: git!(source, ["worktree", "list", "--porcelain"])

  describe "create/2" do
    test "gives a sandboxed task a repository of its own, and any other a worktree", context do
      assert {:ok, %Workspace{copy: true} = mine} = own("task-one")
      assert {:ok, %Workspace{copy: false} = shared} = worktree("task-two")

      # The one is apart from everything git reaches with the server's own
      # rights.
      assert Path.dirname(mine.path) == Path.join(Copy.root(), "app")
      assert Path.dirname(shared.path) == Workspaces.worktrees_dir("app")

      for workspace <- [mine, shared] do
        assert git!(workspace.path, ["rev-parse", "--abbrev-ref", "HEAD"]) == workspace.branch
        assert File.read!(Path.join(workspace.path, "a.txt")) == "one\n"
      end

      # The one is whole in its folder, and the listed checkout knows
      # nothing of it. The other is a worktree of the listed checkout.
      assert File.dir?(Path.join(mine.path, ".git"))
      assert File.regular?(Path.join(shared.path, ".git"))
      refute registered(context.source) =~ mine.path
      assert registered(context.source) =~ shared.path
      refute git!(context.source, ["branch", "--list", "task-one"]) =~ "task-one"
    end

    test "gives the task that comes back to a branch the repository made for it" do
      assert {:ok, first} = own("task-one")
      commit!(first.path, "b.txt", "two\n", "second")
      assert {:ok, again} = own("task-one")
      assert again.id == first.id
      assert File.exists?(Path.join(again.path, "b.txt"))
    end

    test "refuses a branch that is checked out in the listed checkout or a worktree of it",
         context do
      git!(context.source, ["checkout", "--quiet", "-b", "task-one"])
      assert own("task-one") == {:error, {:branch_checked_out, "app", "task-one"}}

      aside = Path.join(context.base, "aside")
      git!(context.source, ["worktree", "add", "--quiet", "-b", "task-two", aside])
      assert own("task-two") == {:error, {:branch_checked_out, "app", "task-two"}}

      assert Joseph.Repo.aggregate(Workspace, :count) == 0
      assert File.ls(Path.join(Copy.root(), "app")) in [{:ok, []}, {:error, :enoent}]
      assert Workspaces.explain({:branch_checked_out, "app", "task-one"}) =~ "task-one"
    end

    test "refuses when nothing the remote has could be the start", context do
      # The remote cannot be reached, and the checkout has no record of it.
      git!(context.source, ["remote", "set-head", "origin", "main"])
      File.rename!(context.remote, context.remote <> ".away")
      git!(context.source, ["update-ref", "-d", "refs/remotes/origin/main"])
      commit!(context.source, "secret.txt", "only here\n", "never published")

      assert {:error, {:no_base, "app", "task-one", _why} = error} = own("task-one")
      assert Workspaces.explain(error) =~ "nothing published"
      assert Joseph.Repo.aggregate(Workspace, :count) == 0
      assert File.ls(Path.join(Copy.root(), "app")) in [{:ok, []}, {:error, :enoent}]
    end

    test "refuses when a listed repository is in the folder of the tasks' repositories",
         context do
      inside = Path.join([Copy.root(), "app", "listed"])
      File.mkdir_p!(Path.dirname(inside))
      git!(context.base, ["clone", "--quiet", context.remote, inside])
      Application.put_env(:joseph, :repos, %{"app" => context.source, "b" => inside})

      assert {:error, {:copies_overlap, "app", _root} = error} = own("task-one")
      assert Workspaces.explain(error) =~ "alone"

      # And so for a remote that is there.
      Application.put_env(:joseph, :repos, %{"app" => context.source})
      git!(context.source, ["remote", "set-url", "origin", inside])
      assert {:error, {:copies_overlap, "app", _root}} = own("task-one")
      git!(context.source, ["remote", "set-url", "origin", "file://" <> inside])
      assert {:error, {:copies_overlap, "app", _root}} = own("task-one")
    end

    test "never makes one for the default branch" do
      assert {:error, {:default_branch, "app", "main"}} = own("main")
    end

    test "replaces a worktree nothing holds with a repository of the task's own, and back",
         context do
      assert {:ok, %Workspace{copy: false} = shared} = worktree("task-one")
      assert {:ok, %Workspace{copy: true} = mine} = own("task-one")
      refute mine.id == shared.id
      refute File.exists?(shared.path)
      refute registered(context.source) =~ shared.path

      assert {:ok, %Workspace{copy: false} = back} = worktree("task-one")
      refute back.id == mine.id
      refute File.exists?(mine.path)
      assert File.regular?(Path.join(back.path, ".git"))
    end

    test "keeps a workspace of the other form that holds work, and says so" do
      assert {:ok, shared} = worktree("task-one")
      File.write!(Path.join(shared.path, "draft.txt"), "not committed\n")
      assert own("task-one") == {:error, {:workspace_form, "app", "task-one", true}}
      assert File.read!(Path.join(shared.path, "draft.txt")) == "not committed\n"

      assert {:ok, mine} = own("task-two")
      File.write!(Path.join(mine.path, "draft.txt"), "not committed\n")
      assert worktree("task-two") == {:error, {:workspace_form, "app", "task-two", false}}
      assert File.read!(Path.join(mine.path, "draft.txt")) == "not committed\n"

      for copy? <- [true, false] do
        text = Workspaces.explain({:workspace_form, "app", "task-one", copy?})
        assert text =~ "task-one"
        refute text =~ "{"
      end
    end
  end

  describe "release/1" do
    test "keeps a task's repository that has files not committed" do
      assert {:ok, mine} = own("task-one")
      File.write!(Path.join(mine.path, "draft.txt"), "not committed\n")

      assert {:kept, {:git, reason}} = Workspaces.release(mine)
      assert reason =~ "not committed"
      assert File.exists?(Path.join(mine.path, "draft.txt"))
      assert Workspaces.get(mine.id).removed_at == nil
    end

    test "takes the branch's commits into the listed checkout before the folder goes",
         context do
      assert {:ok, mine} = own("task-one")
      commit!(mine.path, "b.txt", "two\n", "made by the task")
      id = git!(mine.path, ["rev-parse", "HEAD"])
      # A branch that is not the task's stays behind: the server takes the
      # one it gave.
      git!(mine.path, ["branch", "aside"])

      assert {:removed, %Workspace{removed_at: %DateTime{}}} = Workspaces.release(mine)
      refute File.exists?(mine.path)
      assert git!(context.source, ["rev-parse", "refs/heads/task-one"]) == id
      refute git!(context.source, ["branch", "--list", "aside"]) =~ "aside"
      # Nothing was pushed for it.
      assert git!(context.remote, ["branch", "--format=%(refname:short)"]) == "main"
    end

    test "keeps a repository whose settings hide a draft" do
      assert {:ok, mine} = own("task-one")
      git!(mine.path, ["config", "status.showUntrackedFiles", "no"])
      File.write!(Path.join(mine.path, "draft.txt"), "not committed\n")
      assert {:kept, {:git, _}} = Workspaces.release(mine)
      assert File.exists?(Path.join(mine.path, "draft.txt"))
    end

    test "keeps a repository with commits on another branch" do
      assert {:ok, mine} = own("task-one")
      git!(mine.path, ["checkout", "--quiet", "-b", "aside"])
      commit!(mine.path, "b.txt", "two\n", "aside")
      assert {:kept, {:git, reason}} = Workspaces.release(mine)
      assert reason =~ "not on the task's branch"
      assert File.dir?(mine.path)
    end

    test "keeps both sides when the listed checkout's branch went its own way", context do
      assert {:ok, mine} = own("task-one")
      commit!(mine.path, "b.txt", "two\n", "made by the task")
      git!(context.source, ["checkout", "--quiet", "-b", "task-one"])
      commit!(context.source, "c.txt", "three\n", "made by the user")
      git!(context.source, ["checkout", "--quiet", "main"])
      theirs = git!(context.source, ["rev-parse", "task-one"])

      assert {:kept, {:git, _}} = Workspaces.release(mine)
      assert git!(context.source, ["rev-parse", "task-one"]) == theirs
      assert git!(mine.path, ["log", "-1", "--format=%s", "task-one"]) == "made by the task"
    end

    test "leaves the branch where a push put it, once the folder is gone", context do
      assert {:ok, mine} = own("task-one")
      commit!(mine.path, "b.txt", "two\n", "made by the task")
      id = git!(mine.path, ["rev-parse", "HEAD"])

      git!(context.source, [
        "fetch",
        "--quiet",
        mine.path,
        "task-one:refs/remotes/origin/task-one"
      ])

      assert {:removed, _workspace} = Workspaces.release(mine)
      assert git!(context.source, ["rev-parse", "refs/heads/task-one"]) == id
      # The very commit stays held, whatever becomes of the branch.
      taken = "refs/joseph/taken/#{Path.basename(mine.path)}/#{id}"
      assert git!(context.source, ["rev-parse", taken]) == id
    end

    test "runs nothing the task's repository names", context do
      marker = Path.join(context.base, "marker")
      assert {:ok, mine} = own("task-one")
      commit!(mine.path, "b.txt", "two\n", "made by the task")

      hook = "#!/bin/sh\necho ran >> '#{marker}'\n"
      File.mkdir_p!(Path.join(mine.path, ".git/hooks"))

      for name <- ~w(reference-transaction post-checkout pre-push) do
        path = Path.join(mine.path, ".git/hooks/#{name}")
        File.write!(path, hook)
        File.chmod!(path, 0o755)
      end

      git!(mine.path, ["config", "core.fsmonitor", Path.join(mine.path, ".git/hooks/pre-push")])

      assert {:removed, _workspace} = Workspaces.release(mine)
      refute File.exists?(marker)
      assert git!(context.source, ["log", "-1", "--format=%s", "task-one"]) == "made by the task"
    end
  end

  describe "a task that has to be sandboxed" do
    setup do
      stop_sessions_on_exit()
      Fake.observe()
      Fake.sandbox(true)
      SandboxHelpers.set_up()
      SandboxHelpers.write_policy("git:\n  mode: mixed\nsandbox:\n  repos:\n    app: on\n")
      %{joseph: running_session(%{kind: "coordinator", name: "coordinator"})}
    end

    # The direct lane works in the listed checkout itself, which it
    # fetches for and moves forward before the task starts.
    test "is refused on the default branch's own checkout before that checkout changes",
         %{joseph: joseph} = context do
      other = Path.join(context.base, "other")
      git!(context.base, ["clone", "--quiet", context.remote, "other"])
      commit!(other, "c.txt", "three\n", "made elsewhere")
      git!(other, ["push", "--quiet", "origin", "main"])

      before = {
        git!(context.source, ["rev-parse", "HEAD"]),
        git!(context.source, ["for-each-ref"]),
        length(Sessions.list_sessions()),
        Joseph.Repo.aggregate(Workspace, :count)
      }

      spec = %{type: "repo", repo: "app", lane: "direct"}

      assert {:error, {:sandbox, :direct_lane}} =
               Tasks.start_task(joseph, %{brief: "the brief", workspace: spec})

      assert Workspaces.create(spec, sandbox: true) == {:error, {:sandbox, :direct_lane}}

      assert before == {
               git!(context.source, ["rev-parse", "HEAD"]),
               git!(context.source, ["for-each-ref"]),
               length(Sessions.list_sessions()),
               Joseph.Repo.aggregate(Workspace, :count)
             }

      assert Workspaces.explain({:sandbox, :direct_lane}) =~ "Nothing was started."

      # Outside the sandbox the same request is taken, as it always was.
      SandboxHelpers.write_policy("git:\n  mode: mixed\n")
      assert {:ok, task} = Tasks.start_task(joseph, %{brief: "the brief", workspace: spec})

      assert %Workspace{lane: "direct", copy: false, path: path} =
               Workspaces.get(task.workspace_id)

      assert path == context.source
    end

    test "starts in a repository of its own on a branch", %{joseph: joseph} do
      spec = %{type: "repo", repo: "app", branch: "task-one"}
      assert {:ok, task} = Tasks.start_task(joseph, %{brief: "the brief", workspace: spec})
      assert %Workspace{copy: true, branch: "task-one"} = Workspaces.get(task.workspace_id)
    end

    test "is refused on a server whose git has no sandbox, with nothing made",
         %{joseph: joseph} do
      Application.delete_env(:joseph, :git_jail)
      spec = %{type: "repo", repo: "app", branch: "task-one"}
      count = Joseph.Repo.aggregate(Workspace, :count)

      assert {:error, {:sandbox, :no_git_jail}} =
               Tasks.start_task(joseph, %{brief: "the brief", workspace: spec})

      assert Joseph.Repo.aggregate(Workspace, :count) == count
      assert Workspaces.explain({:sandbox, :no_git_jail}) =~ "Nothing was started."
    end
  end
end
