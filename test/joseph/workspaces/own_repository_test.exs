defmodule Joseph.Workspaces.OwnRepositoryTest do
  # The workspace of a sandboxed task on a repository: a repository of the
  # task's own, where a task outside the sandbox gets a worktree as it
  # always has.
  use Joseph.DataCase

  import ExUnit.CaptureLog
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

  # The server's record of the repository, left behind by a deletion that
  # was cut short, in a folder that cannot be read until its mode is 0o700.
  defp strand_record(mine) do
    removing = Path.join([Copy.root(), ".removing", "app"])
    File.mkdir_p!(removing)
    on_exit(fn -> File.chmod(removing, 0o700) end)
    File.rename!(mine.path <> ".given", Path.join(removing, Path.basename(mine.path) <> ".given"))
    File.chmod!(removing, 0o000)
    removing
  end

  # Has `script` run each time the server asks git for its worktrees.
  defp before_listing(base, script), do: before_git(base, "worktree list", script)

  # Has `script` run each time the server runs git with `args`.
  defp before_git(base, args, script) do
    path = Path.join(base, "slow-bwrap")

    File.write!(path, """
    #!/bin/sh
    case "$*" in *"#{args}"*) #{script} ;; esac
    exec #{System.find_executable("bwrap")} "$@"
    """)

    File.chmod!(path, 0o700)
    Application.put_env(:joseph, :git_jail, path)
  end

  # Runs `fun` with the folder at `away` put back at `path` at the moment
  # the server has seen that it is gone and looks for the repository, which
  # it does before it runs any git.
  defp back_after_look(away, path, fun) do
    test = self()

    tracer =
      spawn_link(fn ->
        receive do
          {:trace, ^test, :call, _repository?} ->
            :erlang.suspend_process(test)
            File.rename!(away, path)
            :erlang.resume_process(test)
        end
      end)

    :erlang.trace_pattern({Joseph.Workspaces.Git, :repository?, 1}, true, [:global])
    :erlang.trace(test, true, [:call, {:tracer, tracer}])

    try do
      fun.()
    after
      :erlang.trace(test, false, [:call])
      :erlang.trace_pattern({Joseph.Workspaces.Git, :repository?, 1}, false, [:global])
    end
  end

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

    # The checkout has tracking refs from an ordinary fetch, and a commit on
    # one that the remote never had.
    test "refuses while the server has never seen the remote", context do
      File.rename!(context.remote, context.remote <> ".away")
      git!(context.source, ["remote", "set-head", "origin", "main"])
      commit!(context.source, "secret.txt", "only here\n", "never published")
      git!(context.source, ["update-ref", "refs/remotes/origin/main", "HEAD"])

      assert {:error, {:never_seen, "app", _why} = error} = own("task-one")
      assert Workspaces.explain(error) =~ "once the remote has answered"
      assert Joseph.Repo.aggregate(Workspace, :count) == 0

      # Once it has, a start needs no answer.
      File.rename!(context.remote <> ".away", context.remote)
      assert {:ok, first} = own("task-one")
      refute File.exists?(Path.join(first.path, "secret.txt"))
      File.rename!(context.remote, context.remote <> ".away")
      assert {:ok, second} = own("task-two")
      refute File.exists?(Path.join(second.path, "secret.txt"))
    end

    test "refuses when the remote has nothing to start from", context do
      git!(context.source, ["remote", "set-head", "origin", "main"])
      git!(context.remote, ["update-ref", "-d", "refs/heads/main"])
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

      # And for one that a listed repository borrows its objects from.
      git!(context.source, ["remote", "set-url", "origin", context.remote])
      borrower = Path.join(context.base, "borrower")
      git!(context.base, ["clone", "--quiet", "--shared", inside, borrower])
      Application.put_env(:joseph, :repos, %{"app" => context.source, "b" => borrower})
      assert {:error, {:copies_overlap, "app", _root}} = own("task-one")

      # Nothing was made there meanwhile.
      assert File.ls!(Copy.root()) == ["app"]
      assert File.ls!(Path.join(Copy.root(), "app")) == ["listed"]
    end

    test "claims only a folder that is not there or is empty", context do
      File.mkdir_p!(Path.join(Copy.root(), "somebody's"))
      # A file in the folder says nothing about whose it is.
      File.write!(Path.join(Copy.root(), ".joseph"), "")
      refute Copy.claimed?()
      assert {:error, {:copies_root, root} = error} = own("task-one")
      assert Workspaces.explain(error) =~ root
      assert Enum.sort(File.ls!(root)) == [".joseph", "somebody's"]

      File.rm_rf!(root)
      elsewhere = Path.join(context.base, "elsewhere")
      File.mkdir_p!(elsewhere)
      File.ln_s!(elsewhere, root)
      assert {:error, {:copies_root, _}} = own("task-one")
      assert File.ls!(elsewhere) == []
      File.rm!(root)

      # A name that is not valid UTF-8 is a name too.
      File.mkdir_p!(root)
      odd = root <> <<"/notes-", 0xFF>>
      :ok = :file.write_file(odd, "x")
      assert {:error, {:copies_root, _}} = own("task-one")
      :ok = :file.delete(odd)

      assert {:ok, _} = own("task-one")
      assert Copy.claimed?()
      assert {:ok, _} = own("task-two")
    end

    test "leaves a repository of the task's own that is somewhere else alone" do
      assert {:ok, mine} = own("task-one")
      outside = Path.join(Workspaces.worktrees_dir("app"), Path.basename(mine.path))
      File.mkdir_p!(Path.dirname(outside))
      File.rename!(mine.path, outside)
      File.rename!(mine.path <> ".given", outside <> ".given")
      moved = mine |> Ecto.Changeset.change(path: outside) |> Joseph.Repo.update!()

      assert {:error, {:copy_outside, ^outside} = error} = own("task-one")
      assert Workspaces.explain(error) =~ outside
      assert {:error, {:copy_outside, ^outside}} = Workspaces.worktree_branch(moved)
      assert {:kept, {:copy_outside, ^outside}} = Workspaces.release(moved)
      assert File.dir?(outside)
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

    test "gives the real reason when a workspace of the other form cannot be removed",
         context do
      assert {:ok, shared} = worktree("task-one")
      before_git(context.base, "worktree remove", "echo 'fatal: no room' >&2; exit 1")
      assert own("task-one") == {:error, {:git, "fatal: no room"}}
      assert Workspaces.get(shared.id).removed_at == nil

      assert {:ok, mine} = own("task-two")
      sleep = System.find_executable("sleep")
      port = Port.open({:spawn_executable, sleep}, args: ["60"], cd: mine.path)
      {:os_pid, pid} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("kill", [to_string(pid)], stderr_to_stdout: true) end)
      assert {:error, {:git, reason}} = worktree("task-two")
      assert reason =~ "a program on this machine still has its folder open"
    end

    test "does not make a missing folder again while other workspaces are in it", context do
      scratch = fn _branch -> Workspaces.create(%{type: "scratch"}) end

      for create <- [&worktree/1, &own/1, scratch] do
        assert {:ok, first} = create.("task-one")
        folder = Path.dirname(first.path)

        # As when the disk it is on is not mounted.
        File.rename!(folder, folder <> "-away")
        on_exit(fn -> File.rename(folder <> "-away", folder) end)
        assert {:error, {:folder_missing, ^folder} = reason} = create.("task-two")
        assert Workspaces.explain(reason) =~ "#{folder} is not there"
        refute File.exists?(folder)
        capture_log(fn -> assert Workspaces.sweep_missing() == [] end)
        assert Workspaces.get(first.id).removed_at == nil

        File.rename!(folder <> "-away", folder)
        assert Workspaces.occupy(first, fn _ -> :used end) == :used
        assert {:ok, second} = create.("task-two")
        for made <- [first, second], do: assert({:removed, _} = Workspaces.release(made))

        # With no workspace left in it, it is made as for a first task.
        File.rename!(folder, Path.join(context.base, Ecto.UUID.generate()))
        assert {:ok, third} = create.("task-three")
        assert {:removed, _} = Workspaces.release(third)
      end
    end

    test "does not make the folder of a worktree from the older layout again" do
      assert {:ok, first} = worktree("task-one")
      folder = Path.join(Joseph.Paths.get(:workspaces), "app")
      flat = Path.join(folder, Path.basename(first.path))
      first |> Ecto.Changeset.change(path: flat) |> Joseph.Repo.update!()
      File.rm_rf!(folder)
      assert worktree("task-two") == {:error, {:folder_missing, folder}}
      refute File.exists?(folder)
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
      assert {:removed, %Workspace{removed_at: %DateTime{}}} = Workspaces.release(mine)
      refute File.exists?(mine.path)
      assert git!(context.source, ["rev-parse", "refs/heads/task-one"]) == id
      refute File.exists?(mine.path <> ".given")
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
      assert reason =~ "not the one checked out"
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

      # What it names is not what git puts in a new repository, so it stays.
      assert {:kept, {:git, _}} = Workspaces.release(mine)
      assert {:ok, _} = Copy.snapshot(context.source, mine.path, "task-one")
      assert {:ok, [_ | _]} = {:ok, [Copy.unsaved(context.source, mine.path, "task-one")]}
      refute File.exists?(marker)
    end
  end

  describe "discard/3" do
    test "deletes a kept repository once the user has seen all that goes with it", context do
      assert {:ok, mine} = own("task-one")
      commit!(mine.path, "b.txt", "two\n", "made by the task")
      id = git!(mine.path, ["rev-parse", "HEAD"])
      git!(mine.path, ["tag", "mine"])
      File.write!(Path.join(mine.path, "draft.txt"), "x\n")
      assert {:kept, {:git, _}} = Workspaces.release(mine)

      assert {:ok, %{lost: lost, ref: ref} = loss} = Workspaces.would_lose(mine)
      assert {"changes that are not committed", ["draft.txt"]} in lost
      assert Enum.any?(lost, fn {_what, names} -> "refs/tags/mine" in names end)
      assert git!(context.source, ["rev-parse", ref]) == id
      assert File.exists?(Path.join(mine.path, "draft.txt"))

      # What was agreed to is all that may go.
      File.write!(Path.join(mine.path, "more.txt"), "x\n")
      assert {:changed, %{lost: now} = loss_now} = Workspaces.discard(mine, loss)
      assert Enum.any?(now, fn {_what, names} -> "more.txt" in names end)
      assert File.exists?(Path.join(mine.path, "draft.txt"))

      assert {:removed, %Workspace{removed_at: %DateTime{}}} =
               Workspaces.discard(mine, loss_now)

      refute File.exists?(mine.path)
      refute File.exists?(mine.path <> ".given")
      assert git!(context.source, ["rev-parse", ref]) == id
      assert Workspaces.discard(mine, loss_now) == {:kept, :already_removed}
    end

    test "deletes nothing when what the list stands for has changed, though it reads the same" do
      assert {:ok, mine} = own("task-one")
      names = ~w(a1 a2 a3 a4 a5)
      write = fn name, text -> File.write!(Path.join(mine.path, name), text) end
      for name <- names, do: write.(name, "one\n")
      File.write!(Path.join(mine.path, ".gitignore"), "/ignored\n")
      assert {:ok, loss} = Workspaces.would_lose(mine)

      changes = [
        fn -> write.("a1", "two\n") end,
        fn -> write.("a5", "six\n") end,
        fn -> write.("ignored", "x\n") end
      ]

      Enum.reduce(changes, loss, fn change, shown ->
        change.()
        assert {:changed, now} = Workspaces.discard(mine, shown)
        assert now.lost == shown.lost
        assert File.dir?(mine.path)
        now
      end)

      assert {:ok, shown} = Workspaces.would_lose(mine)
      assert {:removed, _} = Workspaces.discard(mine, shown)
    end

    test "one with read-only folders goes, and so does what an unfinished deletion left" do
      sealed = fn mine ->
        dir = Path.join(mine.path, "cache/sealed")
        File.mkdir_p!(dir)
        File.write!(Path.join(dir, "x.txt"), "x\n")
        File.mkdir_p!(Path.join(mine.path, ".git/info"))
        File.write!(Path.join(mine.path, ".git/info/exclude"), "/cache/\n")
        File.chmod!(dir, 0o555)
        on_exit(fn -> File.chmod(dir, 0o755) end)
      end

      assert {:ok, mine} = own("task-one")
      sealed.(mine)
      assert {:ok, shown} = Workspaces.would_lose(mine)
      assert {:removed, _} = Workspaces.discard(mine, shown, unknown: true)
      refute File.exists?(mine.path)

      # What is left when a deletion stops after the git folder.
      assert {:ok, mine} = own("task-two")
      sealed.(mine)
      File.rm_rf!(Path.join(mine.path, ".git"))
      assert {:kept, _} = Workspaces.release(mine)
      assert {:ok, %{unread: [_ | _]} = shown} = Workspaces.would_lose(mine)
      assert {:removed, _} = Workspaces.discard(mine, shown, unknown: true)
      refute File.exists?(mine.path)
      assert {:ok, _} = own("task-two")
    end

    test "a repository that cannot be found is gone only when the folder of them all is there" do
      assert {:ok, mine} = own("task-one")
      root = Copy.root()
      File.rename!(root, root <> "-away")
      assert {:kept, {:copy_outside, _}} = Workspaces.release(mine)
      File.rename!(root <> "-away", root)
      assert Workspaces.get(mine.id).removed_at == nil
      File.rm_rf!(mine.path)
      assert {:removed, _} = Workspaces.release(mine)
    end

    test "deletes nothing that was written while it looked, and puts the folder back" do
      assert {:ok, mine} = own("task-one")
      assert {:ok, loss} = Workspaces.would_lose(mine)

      port =
        Port.open({:spawn_executable, "/bin/sh"}, [:binary, cd: mine.path, args: ["-c", "cat"]])

      assert {:kept, {:git, reason}} = Workspaces.discard(mine, loss)
      assert reason =~ "still has its folder open"
      assert {:kept, {:git, ^reason}} = Workspaces.release(mine)
      assert File.dir?(mine.path)
      Port.close(port)

      # A server that stopped after it moved the folder aside.
      aside = Path.join([Copy.root(), ".removing", "app", Path.basename(mine.path)])
      File.mkdir_p!(Path.dirname(aside))
      File.rename!(mine.path, aside)
      assert {:ok, %{lost: []}} = Workspaces.would_lose(mine)
      assert File.dir?(mine.path)

      # The same, with the folder it was in gone and no way to make it.
      for end_of <- ["", ".given"], do: File.rename!(mine.path <> end_of, aside <> end_of)
      File.rmdir!(Path.dirname(mine.path))
      File.chmod!(Copy.root(), 0o500)
      released = Workspaces.release(mine)
      File.chmod!(Copy.root(), 0o700)
      assert {:kept, {:git, reason}} = released
      assert reason =~ "could not be put back"
      assert Workspaces.get(mine.id).removed_at == nil
      assert {:removed, _} = Workspaces.release(mine)
      refute File.exists?(aside)
    end

    test "never takes a repository that waits to be put back for one that is gone" do
      assert {:ok, mine} = own("task-one")
      root = Copy.root()
      parent = Path.dirname(mine.path)
      removing = Path.join([root, ".removing", "app"])
      aside = Path.join(removing, Path.basename(mine.path))
      File.mkdir_p!(removing)

      on_exit(fn ->
        File.chmod(root, 0o700)
        File.chmod(removing, 0o700)
      end)

      assert {:ok, gone} = own("task-two")
      File.rm_rf!(gone.path)
      assert {:ok, nothing} = Workspaces.would_lose(gone)
      assert {:removed, _} = Workspaces.discard(gone, nothing)

      # Its folder cannot be made again, or nobody can see what waits.
      for {shut, mode, parent?} <- [{root, 0o500, false}, {removing, 0o000, true}] do
        for end_of <- ["", ".given"], do: File.rename!(mine.path <> end_of, aside <> end_of)
        unless parent?, do: File.rm_rf!(parent)
        File.chmod!(shut, mode)

        answers = [
          Workspaces.would_lose(mine),
          Workspaces.discard(mine, nothing),
          Workspaces.release(mine),
          Workspaces.occupy(mine, fn _ -> :used end),
          own("task-one")
        ]

        assert Workspaces.sweep_missing() == []
        File.chmod!(shut, 0o700)

        assert [{:kept, _}, {:kept, _}, {:kept, _}, {:error, _}, {:error, _}] = answers

        for {_, reason} <- answers do
          assert {:git, text} = reason
          assert text =~ "could not be put back"
        end

        assert Workspaces.get(mine.id).removed_at == nil
        assert Workspaces.occupy(mine, fn _ -> :used end) == :used
        assert File.dir?(mine.path)
      end
    end

    test "never takes a workspace that cannot be looked at for one that is gone" do
      assert {:ok, mine} = own("task-one")
      assert {:ok, shared} = worktree("task-two")
      assert {:ok, scratch} = Workspaces.create(%{type: "scratch"})

      for workspace <- [mine, shared, scratch] do
        parent = Path.dirname(workspace.path)
        mode = File.stat!(parent).mode
        on_exit(fn -> File.chmod(parent, mode) end)
        File.chmod!(parent, 0o000)

        answers = [
          Workspaces.occupy(workspace, fn _ -> :used end),
          case workspace.branch do
            "task-one" -> own("task-one")
            "task-two" -> worktree("task-two")
            nil -> Workspaces.occupy(workspace, fn _ -> :used end)
          end
        ]

        # The branch asked for in the other form gets the same answer.
        other = if workspace.copy, do: &worktree/1, else: &own/1
        answers = if(workspace.branch, do: [other.(workspace.branch)], else: []) ++ answers

        {swept, log} = with_log(fn -> Workspaces.sweep_missing() end)
        released = Workspaces.release(workspace)
        File.chmod!(parent, mode)
        assert log =~ "could not look at #{workspace.path}: permission denied"

        for answer <- answers do
          assert {:error, {:git, reason}} = answer
          assert reason =~ "could not look at #{workspace.path}: permission denied"
        end

        assert swept == []
        assert {:kept, _reason} = released
        assert Workspaces.get(workspace.id).removed_at == nil
        assert Workspaces.occupy(workspace, fn _ -> :used end) == :used
      end
    end

    test "never forgets a workspace while the folder that holds it is not there", context do
      assert {:ok, mine} = own("task-one")
      assert {:ok, shared} = worktree("task-two")
      assert {:ok, scratch} = Workspaces.create(%{type: "scratch"})
      assert {:ok, gone} = own("task-three")
      File.rm_rf!(gone.path)
      assert {:ok, nothing} = Workspaces.would_lose(gone)

      # As when the disk they are on is not mounted.
      for {workspace, disk} <- [
            {mine, Copy.root()},
            {shared, Path.dirname(shared.path)},
            {scratch, Path.dirname(scratch.path)}
          ] do
        File.rename!(disk, disk <> "-away")
        on_exit(fn -> File.rename(disk <> "-away", disk) end)

        occupied = Workspaces.occupy(workspace, fn _ -> :used end)

        kept =
          [Workspaces.release(workspace)] ++
            if workspace.copy,
              do: [Workspaces.would_lose(workspace), Workspaces.discard(workspace, nothing)],
              else: []

        swept = Workspaces.sweep_missing()
        File.rename!(disk <> "-away", disk)

        assert {:error, {:git, reason}} = occupied
        assert reason =~ "#{Path.dirname(workspace.path)}, is not there"
        for answer <- kept, do: assert({:kept, _reason} = answer)
        refute workspace.id in Enum.map(swept, & &1.id)
        assert Workspaces.get(workspace.id).removed_at == nil
        assert Workspaces.occupy(workspace, fn _ -> :used end) == :used
      end

      assert registered(context.source) =~ shared.path
    end

    test "never forgets a repository that waits to be put back where a link leads nowhere" do
      assert {:ok, mine} = own("task-one")
      aside = Path.join([Copy.root(), ".removing", "app", Path.basename(mine.path)])
      File.mkdir_p!(Path.dirname(aside))
      for end_of <- ["", ".given"], do: File.rename!(mine.path <> end_of, aside <> end_of)
      File.ln_s!("/nowhere", mine.path)

      assert Workspaces.sweep_missing() == []
      assert {:error, {:git, reason}} = Workspaces.occupy(mine, fn _ -> :used end)
      assert reason =~ "is not a folder"
      assert {:kept, _reason} = Workspaces.release(mine)
      assert Workspaces.get(mine.id).removed_at == nil

      File.rm!(mine.path)
      assert Workspaces.occupy(mine, fn _ -> :used end) == :used
      assert File.dir?(mine.path)
    end

    test "leaves a worktree that comes back while the server looks at it", context do
      looks = [
        {&Workspaces.release/1, {:kept, :workspace_changed}},
        {&Workspaces.occupy(&1, fn _ -> :used end), {:error, :workspace_changed}},
        {fn _ -> Workspaces.sweep_missing() end, []}
      ]

      # Git deletes such a file with the worktree, and says nothing.
      File.write!(Path.join(context.source, ".git/info/exclude"), "*.local\n")
      away = Path.join(context.base, "away")

      for back <- [:before_git, :while_listing], {look, answer} <- looks do
        assert {:ok, shared} = worktree("task-two")
        File.write!(Path.join(shared.path, "settings.local"), "mine\n")
        File.rename!(shared.path, away)

        capture_log(fn ->
          if back == :before_git do
            assert back_after_look(away, shared.path, fn -> look.(shared) end) == answer
          else
            before_listing(context.base, "[ -d '#{away}' ] && mv '#{away}' '#{shared.path}'")
            assert look.(shared) == answer
          end
        end)

        assert File.read!(Path.join(shared.path, "settings.local")) == "mine\n"
        assert registered(context.source) =~ shared.path
        assert Workspaces.get(shared.id).removed_at == nil
        assert Workspaces.occupy(shared, fn _ -> :used end) == :used
      end
    end

    test "gives a new task the worktree that comes back while git is asked about it",
         context do
      stop_sessions_on_exit()
      joseph = running_session(%{kind: "coordinator", name: "coordinator"})
      assert {:ok, shared} = worktree("task-two")
      away = Path.join(context.base, "away")
      File.rename!(shared.path, away)
      before_listing(context.base, "[ -d '#{away}' ] && mv '#{away}' '#{shared.path}'")

      spec = %{type: "repo", repo: "app", branch: "task-two"}
      assert {:ok, task} = Tasks.start_task(joseph, %{brief: "a", workspace: spec})
      assert task.workspace_id == shared.id
    end

    test "gives git's own reason when it cannot forget a missing worktree", context do
      assert {:ok, shared} = worktree("task-two")
      File.rm_rf!(shared.path)
      before_git(context.base, "worktree remove", "echo 'fatal: no room' >&2; exit 1")

      log = capture_log(fn -> assert Workspaces.sweep_missing() == [] end)
      assert log =~ "was not marked removed: fatal: no room"
      refute log =~ "unlock"
      assert Workspaces.release(shared) == {:kept, {:git, "fatal: no room"}}
      assert Workspaces.occupy(shared, fn _ -> :used end) == {:error, {:git, "fatal: no room"}}
      assert Workspaces.get(shared.id).removed_at == nil
    end

    test "keeps the row of a missing worktree while git cannot be asked about it", context do
      assert {:ok, shared} = worktree("task-two")
      File.rm_rf!(shared.path)
      git = Path.join(context.source, ".git")
      File.rename!(git, git <> "-away")

      log = capture_log(fn -> assert Workspaces.sweep_missing() == [] end)
      assert log =~ "is not a git repository"
      assert {:error, _reason} = Workspaces.occupy(shared, fn _ -> :used end)
      assert Workspaces.get(shared.id).removed_at == nil

      # Git still had its branch, and lets go of it now.
      File.rename!(git <> "-away", git)
      assert registered(context.source) =~ shared.path
      assert [%Workspace{}] = Workspaces.sweep_missing()
      refute registered(context.source) =~ shared.path
      assert {:ok, _new} = worktree("task-two")
    end

    test "does not use a repository whose record waits to be put back" do
      assert {:ok, mine} = own("task-one")
      assert {:ok, %{lost: [], unread: []} = shown} = Workspaces.would_lose(mine)
      removing = strand_record(mine)

      answers = [
        Workspaces.would_lose(mine),
        Workspaces.discard(mine, shown),
        Workspaces.release(mine),
        Workspaces.occupy(mine, fn _ -> :used end)
      ]

      File.chmod!(removing, 0o700)
      assert [{:kept, reason}, {:kept, reason}, {:kept, reason}, {:error, reason}] = answers
      assert {:git, text} = reason
      assert text =~ "could not be put back"
      assert File.dir?(mine.path)
      assert Workspaces.get(mine.id).removed_at == nil

      assert Workspaces.would_lose(mine) == {:ok, shown}
      assert Workspaces.occupy(mine, fn _ -> :used end) == :used
      assert {:removed, _} = Workspaces.discard(mine, shown)
    end

    test "leaves a repository that a task uses, and any other workspace", context do
      stop_sessions_on_exit()
      assert {:ok, mine} = own("task-one")
      assert {:ok, loss} = Workspaces.would_lose(mine)
      session = running_session(%{workspace_id: mine.id})
      assert Workspaces.would_lose(mine) == {:kept, :in_use}
      assert Workspaces.discard(mine, loss) == {:kept, :in_use}
      assert File.dir?(mine.path)
      assert session.workspace_id == mine.id

      assert {:ok, shared} = worktree("task-two")
      assert Workspaces.would_lose(shared) == {:kept, :not_removable}
      assert Workspaces.discard(shared, loss) == {:kept, :not_removable}
      assert File.dir?(shared.path)
      assert registered(context.source) =~ shared.path
    end

    test "forgets one whose folder the user deleted, wherever it was", context do
      for branch <- ["task-one", "task-two"] do
        assert {:ok, mine} = own(branch)
        File.rm_rf!(mine.path)

        # One that was made while the workspaces were kept somewhere else.
        if branch == "task-two" do
          gone = Path.join(context.base, "gone/.sandboxed/app/task-two")
          File.mkdir_p!(Path.dirname(gone))
          mine |> Ecto.Changeset.change(path: gone) |> Joseph.Repo.update!()
        end

        assert {:ok, %{lost: [{nothing, []}]} = loss} = Workspaces.would_lose(mine)
        assert nothing =~ "its folder is not there"
        assert {:removed, %Workspace{removed_at: %DateTime{}}} = Workspaces.discard(mine, loss)
      end
    end

    test "says that nobody looked when the repository is not listed any more" do
      assert {:ok, mine} = own("task-one")
      Application.put_env(:joseph, :repos, %{})
      assert {:ok, %{unread: [everything], ref: nil} = loss} = Workspaces.would_lose(mine)
      assert everything =~ "everything in it"

      # The user has to agree to what the server cannot say as well.
      assert Workspaces.discard(mine, loss) == {:kept, :unknown}
      assert File.dir?(mine.path)
      assert {:removed, _} = Workspaces.discard(mine, loss, unknown: true)
      refute File.exists?(mine.path)
    end
  end

  describe "a task that has to be sandboxed" do
    setup do
      stop_sessions_on_exit()
      Fake.observe()
      Fake.sandbox(true)
      SandboxHelpers.set_up()

      SandboxHelpers.write_policy(
        "workspaces:\n  git_mode: mixed\nsandbox:\n  repos:\n    app: on\n"
      )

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
      SandboxHelpers.write_policy("workspaces:\n  git_mode: mixed\n")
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

    test "leaves a repository it could not take, though it could be put back a moment later",
         %{joseph: joseph} do
      assert {:ok, mine} = own("task-one")
      removing = strand_record(mine)
      handler = "clears-#{mine.id}"

      # `Workspaces.release/1` asks whether a session uses the workspace
      # before it deletes anything. The fault is over by then.
      :telemetry.attach(
        handler,
        [:joseph, :repo, :query],
        fn _event, _times, %{query: query}, _config ->
          if query =~ "cleaned_up_at\" IS NULL", do: File.chmod!(removing, 0o700)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      spec = %{type: "repo", repo: "app", branch: "task-one"}
      answer = Tasks.start_task(joseph, %{brief: "the brief", workspace: spec})
      :telemetry.detach(handler)

      assert {:error, {:git, reason}} = answer
      assert reason =~ "could not be put back"
      assert File.dir?(mine.path)
      assert Workspaces.get(mine.id).removed_at == nil
    end

    test "leaves no repository behind when the task itself cannot be made", %{joseph: joseph} do
      spec = %{type: "repo", repo: "app", branch: "task-one"}

      assert {:error, %Ecto.Changeset{}} =
               Tasks.start_task(joseph, %{brief: "the brief", name: 1, workspace: spec})

      assert [%Workspace{removed_at: %DateTime{}, path: path}] =
               Joseph.Repo.all(Workspace) |> Enum.filter(&(&1.branch == "task-one"))

      refute File.exists?(path)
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
