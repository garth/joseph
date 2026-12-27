defmodule Joseph.Workspaces.PushTest do
  # The push the server makes for a sandboxed task: its own branch and
  # nothing else, with nothing of the repository's run. Works on real git
  # repositories in the temporary directory, with a stand-in for gh.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.SandboxHelpers
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Push

  @pr "https://github.com/example/app/pull/12"

  setup do
    stop_sessions_on_exit()

    base =
      Path.join(System.tmp_dir!(), "joseph-test/push-#{System.unique_integer([:positive])}")

    source = Path.join(base, "source")
    remote = Path.join(base, "remote.git")

    File.mkdir_p!(source)
    git!(source, ["init", "--quiet", "--initial-branch", "main"])
    git!(source, ["config", "user.name", "Test"])
    git!(source, ["config", "user.email", "test@example.com"])
    File.write!(Path.join(source, "README.md"), "hello\n")
    git!(source, ["add", "README.md"])
    git!(source, ["commit", "--quiet", "-m", "first"])
    git!(source, ["init", "--quiet", "--bare", "--initial-branch", "main", remote])
    git!(source, ["remote", "add", "origin", remote])
    git!(source, ["push", "--quiet", "origin", "main"])
    git!(source, ["remote", "set-head", "origin", "main"])

    Application.put_env(:joseph, :repos, %{"app" => source})
    # The remotes here are folders, which the server otherwise never pushes to.
    Application.put_env(:joseph, :git_push_local, true)

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      Application.delete_env(:joseph, :git_push_local)
      File.rm_rf!(base)
      File.rm_rf!(Path.join(Paths.get(:workspaces), "app"))
      File.rm_rf!(Paths.get(:config))
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})

    {:ok, task} =
      Tasks.start_task(coordinator, %{
        brief: "a",
        name: "task-one",
        workspace: %{type: "repo", repo: "app", branch: "task-one"}
      })

    workspace = Workspaces.get(task.workspace_id)
    File.write!(Path.join(workspace.path, "new.txt"), "work\n")
    git!(workspace.path, ["add", "new.txt"])
    git!(workspace.path, ["commit", "--quiet", "-m", "work"])

    %{base: base, source: source, remote: remote, task: task, workspace: workspace}
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp branches(remote),
    do:
      remote
      |> git!(["for-each-ref", "--format=%(refname:short)", "refs/heads"])
      |> String.split()

  defp refused(task) do
    assert {:error, {:push, reason}} = Push.run(task, "A title", nil)
    reason
  end

  # Makes the worktree's `.git` file name a repository inside the
  # worktree, which holds the task's commits and whose remotes all have
  # the address `url`. A task can do as much with what it may write.
  defp plant(workspace, url) do
    planted = Path.join(workspace.path, ".planted")
    git!(workspace.path, ["init", "--quiet", "--bare", "--initial-branch", "task-one", planted])
    git!(planted, ["fetch", "--quiet", workspace.path, "task-one:task-one"])
    for remote <- ~w(origin github upstream), do: git!(planted, ["remote", "add", remote, url])
    File.write!(Path.join(workspace.path, ".git"), "gitdir: #{planted}\n")
    assert git!(workspace.path, ["remote", "get-url", "origin"]) == url
    planted
  end

  test "the task's branch goes to the remote, and nothing else does", context do
    %{task: task, workspace: workspace, remote: remote, source: source} = context
    git!(source, ["branch", "other"])

    assert {:ok, %{branch: "task-one", remote: "origin", pr_url: nil}} =
             Push.run(task, "A title", "text")

    assert branches(remote) == ~w(main task-one)
    assert git!(remote, ["rev-parse", "task-one"]) == git!(workspace.path, ["rev-parse", "HEAD"])

    # The server knows the branch is there, so the task may complete.
    assert {:ok, %{uncommitted: [], unpushed: 0}} = Workspaces.unsaved(workspace)
    assert {:ok, _task} = Tasks.complete_task(task, %{outcome: "done"})
  end

  @tag :bwrap
  test "the push runs in the sandbox of the server's git, when it has one", context do
    %{task: task, remote: remote} = context
    jail = Application.get_env(:joseph, :git_jail)
    Application.put_env(:joseph, :git_jail, System.find_executable("bwrap"))

    on_exit(fn ->
      if jail,
        do: Application.put_env(:joseph, :git_jail, jail),
        else: Application.delete_env(:joseph, :git_jail)
    end)

    assert {:ok, _pushed} = Push.run(task, "A title", nil)
    assert branches(remote) == ~w(main task-one)
  end

  test "a later commit is pushed by a second call",
       %{task: task, workspace: workspace} = context do
    assert {:ok, _pushed} = Push.run(task, "A title", nil)

    File.write!(Path.join(workspace.path, "more.txt"), "more\n")
    git!(workspace.path, ["add", "more.txt"])
    git!(workspace.path, ["commit", "--quiet", "-m", "more"])

    assert {:ok, _pushed} = Push.run(task, "A title", nil)

    assert git!(context.remote, ["rev-parse", "task-one"]) ==
             git!(workspace.path, ["rev-parse", "HEAD"])
  end

  test "a push is never forced", %{task: task, workspace: workspace, remote: remote} do
    assert {:ok, _pushed} = Push.run(task, "A title", nil)
    there = git!(remote, ["rev-parse", "task-one"])

    # The task rewrites its branch, so that the remote's has a commit it lacks.
    git!(workspace.path, ["commit", "--quiet", "--amend", "-m", "rewritten"])

    assert refused(task) =~ "never forces a push"
    assert git!(remote, ["rev-parse", "task-one"]) == there
  end

  test "the default branch is never pushed, and neither is a branch when it is not known",
       %{task: task, source: source, remote: remote} do
    # The remote says which branch is its default. The repository's record
    # of it still names main, and is not what counts.
    git!(remote, ["branch", "task-one", "main"])
    git!(remote, ["symbolic-ref", "HEAD", "refs/heads/task-one"])

    assert git!(source, ["symbolic-ref", "refs/remotes/origin/HEAD"]) ==
             "refs/remotes/origin/main"

    assert refused(task) =~ "is the remote's default branch"

    # With a remote that names none, nothing tells the two apart.
    git!(remote, ["symbolic-ref", "HEAD", "refs/heads/gone"])
    assert refused(task) =~ "default branch could not be found"

    assert git!(remote, ["rev-parse", "task-one"]) == git!(remote, ["rev-parse", "main"])
  end

  describe "where the push goes" do
    setup %{base: base} do
      elsewhere = Path.join(base, "elsewhere.git")
      git!(base, ["init", "--quiet", "--bare", "--initial-branch", "main", elsewhere])
      %{elsewhere: elsewhere}
    end

    test "is read in the listed checkout, whatever the worktree's own files name", context do
      %{task: task, workspace: workspace, remote: remote, elsewhere: elsewhere} = context
      plant(workspace, elsewhere)

      assert {:ok, %{branch: "task-one", remote: "origin"}} =
               Push.run(%{task | sandbox: true}, "A title", "text")

      assert branches(elsewhere) == []
      assert branches(remote) == ~w(main task-one)
    end

    test "is not what the worktree's own settings say", context do
      %{task: task, workspace: workspace, source: source, remote: remote} = context
      %{elsewhere: elsewhere} = context
      git!(source, ["config", "extensions.worktreeConfig", "true"])
      git!(workspace.path, ["config", "--worktree", "remote.origin.url", elsewhere])
      git!(workspace.path, ["config", "--worktree", "remote.origin.pushurl", elsewhere])
      assert git!(workspace.path, ["remote", "get-url", "--push", "origin"]) == elsewhere

      assert {:ok, %{branch: "task-one", remote: "origin"}} = Push.run(task, "A title", nil)
      assert branches(elsewhere) == []
      assert branches(remote) == ~w(main task-one)
    end

    test "needs the repository to list the worktree, on the task's branch", context do
      %{task: task, workspace: workspace, source: source, remote: remote} = context
      git!(source, ["worktree", "remove", "--force", workspace.path])
      File.mkdir_p!(workspace.path)

      assert refused(task) =~ "does not list the task's worktree"
      assert branches(remote) == ~w(main)
    end

    test "needs the repository to be listed still", %{task: task, remote: remote} do
      Application.put_env(:joseph, :repos, %{})

      assert refused(task) =~ "is not listed any more"
      assert branches(remote) == ~w(main)
    end
  end

  test "only the branch the workspace was made with is pushed", context do
    %{task: task, workspace: workspace, remote: remote} = context
    git!(workspace.path, ["checkout", "--quiet", "-b", "another"])

    assert refused(task) =~ "not on the task's branch"
    assert branches(remote) == ~w(main)
  end

  test "nothing the task wrote in the repository's settings or hooks is run", context do
    %{task: task, workspace: workspace, source: source, remote: remote, base: base} = context
    marker = Path.join(base, "ran")
    script = Path.join(base, "script")
    File.write!(script, "#!/bin/sh\ntouch #{marker}\nexec \"$@\"\n")
    File.chmod!(script, 0o755)

    hooks = Path.join(source, ".git/hooks")
    File.mkdir_p!(hooks)

    for name <- ~w(pre-push reference-transaction) do
      File.write!(Path.join(hooks, name), "#!/bin/sh\ntouch #{marker}\n")
      File.chmod!(Path.join(hooks, name), 0o755)
    end

    git!(workspace.path, ["config", "remote.origin.receivepack", "#{script} git-receive-pack"])
    git!(workspace.path, ["config", "core.sshCommand", script])
    git!(workspace.path, ["config", "core.fsmonitor", script])
    git!(workspace.path, ["config", "push.default", "matching"])
    git!(workspace.path, ["config", "remote.origin.push", "+refs/heads/*:refs/heads/*"])
    git!(workspace.path, ["config", "remote.origin.mirror", "true"])
    git!(source, ["branch", "other"])

    # The test's own git has run the hooks by now.
    assert File.exists?(marker)
    File.rm!(marker)

    assert {:ok, _pushed} = Push.run(task, "A title", nil)
    assert branches(remote) == ~w(main task-one)
    refute File.exists?(marker)
  end

  test "a remote with an address of its own for pushes is pushed to there", context do
    %{task: task, workspace: workspace, remote: remote, base: base} = context
    elsewhere = Path.join(base, "elsewhere.git")
    git!(base, ["init", "--quiet", "--bare", "--initial-branch", "main", elsewhere])
    git!(workspace.path, ["config", "remote.origin.pushurl", elsewhere])

    assert {:ok, _pushed} = Push.run(task, "A title", nil)
    assert branches(elsewhere) == ~w(task-one)
    assert branches(remote) == ~w(main)

    # Git would push to each of several, and the server pushes to none.
    git!(workspace.path, ["config", "--add", "remote.origin.pushurl", remote])
    assert refused(task) =~ "several addresses"
  end

  test "a repository on this machine is not pushed to, since its hooks would run", context do
    Application.delete_env(:joseph, :git_push_local)

    assert refused(context.task) =~ "does not push to a repository on this machine"
    assert branches(context.remote) == ~w(main)
  end

  test "a repository that borrows another's objects is not pushed", context do
    %{task: task, source: source, base: base, remote: remote} = context
    File.mkdir_p!(Path.join(source, ".git/objects/info"))
    File.mkdir_p!(Path.join(base, "other"))

    File.write!(
      Path.join(source, ".git/objects/info/alternates"),
      Path.join(base, "other") <> "\n"
    )

    assert refused(task) =~ "borrows objects"
    assert branches(remote) == ~w(main)
  end

  test "a repository under sandbox.no_push is not pushed", %{task: task, remote: remote} do
    SandboxHelpers.write_policy("sandbox:\n  no_push: [app]")

    assert refused(task) =~ "sandbox.no_push"
    assert branches(remote) == ~w(main)
  end

  test "a task with no branch of its own has nothing to push" do
    assert {:error, {:push, reason}} = Push.run(running_session(), "A title", nil)
    assert reason =~ "only a task with a branch of its own"
  end

  test "the pull request needs a title", %{task: task} do
    assert {:error, {:push, "the pull request needs a title"}} = Push.run(task, " \n ", nil)
  end

  describe "the pull request" do
    setup %{base: base, source: source} do
      # For gh, which is told the repository's name. Nothing talks to it.
      git!(source, ["remote", "add", "github", "https://github.com/example/app.git"])
      gh = Path.join(base, "gh")

      # None is open until one has been made.
      File.write!(gh, """
      #!/bin/sh
      echo "$PWD: $*" >> "#{base}/gh-args"
      case "$2" in
        view) [ -e "#{base}/opened" ] || { echo 'no pull requests found' >&2; exit 1; } ;;
        create) touch "#{base}/opened"; echo "Creating pull request" >&2 ;;
      esac
      echo "#{@pr}"
      """)

      File.chmod!(gh, 0o755)
      Application.put_env(:joseph, :gh, gh)
      on_exit(fn -> Application.put_env(:joseph, :gh, false) end)
      :ok
    end

    test "is opened against the default branch and recorded on the task", context do
      %{task: task, base: base} = context

      assert {:ok, %{pr_url: @pr, note: nil}} = Push.run(task, "--fill a\ntitle", "--web\ntext")
      assert Sessions.get_session(task.id).pr_url == @pr

      # Away from the worktree, with the title and the text as values.
      args = File.read!(Path.join(base, "gh-args"))

      assert args =~
               "/: pr create --repo example/app --head task-one --base main " <>
                 "--title=--fill a title --body=--web\ntext"

      # A second call finds the one that is open and makes no other.
      assert {:ok, %{pr_url: @pr}} = Push.run(task, "Another", nil)
      assert length(Regex.scan(~r/pr create/, File.read!(Path.join(base, "gh-args")))) == 1
    end

    test "is for the listed repository and the remote's default branch", context do
      %{task: task, workspace: workspace, source: source, base: base} = context

      # What a task can write: its worktree's files, and the repository's
      # record of the remote's default branch.
      plant(workspace, "https://github.com/example/other.git")
      git!(source, ["update-ref", "refs/remotes/origin/other", "main"])
      git!(source, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/other"])

      assert {:ok, %{pr_url: @pr}} = Push.run(task, "A title", "text")
      args = File.read!(Path.join(base, "gh-args"))
      assert args =~ "pr create --repo example/app --head task-one --base main "
      refute args =~ "example/other"

      # The one that is open is looked for in the same repository.
      assert Workspaces.pull_request(workspace) == @pr
      refute File.read!(Path.join(base, "gh-args")) =~ "example/other"
    end

    test "is left out where the policy has tasks end with a push", %{task: task, base: base} do
      SandboxHelpers.write_policy("workspaces:\n  repo_finish: push")

      assert {:ok, %{pr_url: nil, note: nil}} = Push.run(task, "A title", nil)
      refute File.exists?(Path.join(base, "gh-args"))
    end

    test "that gh could not open leaves the branch pushed, with a note", context do
      %{task: task, base: base, remote: remote} = context
      File.write!(Path.join(base, "gh"), "#!/bin/sh\necho 'token=hunter2' >&2\nexit 1\n")

      assert {:ok, %{pr_url: nil, note: note}} = Push.run(task, "A title", nil)
      assert note =~ "could not be opened"
      refute note =~ "hunter2"
      assert branches(remote) == ~w(main task-one)
    end
  end

  describe "the push_branch tool" do
    test "is listed for a sandboxed task and for no other", %{task: task} do
      names = fn caller -> caller |> Tools.list() |> Enum.map(& &1.name) end

      refute "push_branch" in names.(task)
      assert "push_branch" in names.(%{task | sandbox: true})

      assert Tools.call(task, "push_branch", %{"title" => "A title"}) == :unknown_tool
    end

    test "pushes, and says in the server's words why it did not", context do
      %{task: task, remote: remote} = context
      task = %{task | sandbox: true}

      assert {:ok, %{pushed: true, branch: "task-one", remote: "origin"} = result} =
               Tools.call(task, "push_branch", %{"title" => "A title"})

      refute Map.has_key?(result, :pr_url)
      assert branches(remote) == ~w(main task-one)

      SandboxHelpers.write_policy("sandbox:\n  no_push: [app]")

      assert {:error, "the branch was not pushed: the policy keeps" <> _} =
               Tools.call(task, "push_branch", %{"title" => "A title"})
    end
  end
end
