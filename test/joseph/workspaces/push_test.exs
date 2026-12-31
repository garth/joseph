defmodule Joseph.Workspaces.PushTest do
  # The push the server makes for a sandboxed task: its own branch as the
  # server took it and nothing else, with nothing of the task's
  # repository run. Works on real git repositories in the temporary
  # directory, with a stand-in for gh. The task's repository is made by
  # git in bubblewrap, so the tests need one that can make a sandbox.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.SandboxHelpers
  alias Joseph.Sessions
  alias Joseph.Tasks
  alias Joseph.Workspaces
  alias Joseph.Workspaces.{Copy, Push}

  @moduletag :bwrap
  @moduletag skip: !SandboxHelpers.usable?() && "bubblewrap cannot make a sandbox here"

  @pr "https://github.com/example/app/pull/12"

  setup do
    stop_sessions_on_exit()

    base =
      Path.join(System.tmp_dir!(), "joseph-test/push-#{System.unique_integer([:positive])}")

    source = Path.join(base, "source")
    remote = Path.join(base, "remote.git")

    File.mkdir_p!(source)
    git!(source, ["init", "--quiet", "--initial-branch", "main"])
    File.write!(Path.join(source, "README.md"), "hello\n")
    git!(source, ["add", "README.md"])
    git!(source, ["commit", "--quiet", "-m", "first"])
    git!(source, ["init", "--quiet", "--bare", "--initial-branch", "main", remote])
    git!(source, ["remote", "add", "origin", remote])
    git!(source, ["push", "--quiet", "origin", "main"])
    git!(source, ["remote", "set-head", "origin", "main"])

    jail = Application.get_env(:joseph, :git_jail)
    Application.put_env(:joseph, :git_jail, SandboxHelpers.bwrap())
    Application.put_env(:joseph, :repos, %{"app" => source})
    # The remotes here are folders, which the server otherwise never pushes to.
    Application.put_env(:joseph, :git_push_local, true)
    # Each test asks the remote afresh.
    Application.put_env(:joseph, :fetch_gap, 0)

    SandboxHelpers.set_up()
    SandboxHelpers.write_policy("sandbox:\n  default: on")
    Fake.sandbox(true)

    on_exit(fn ->
      if jail,
        do: Application.put_env(:joseph, :git_jail, jail),
        else: Application.delete_env(:joseph, :git_jail)

      Application.delete_env(:joseph, :repos)
      Application.delete_env(:joseph, :git_push_local)
      Application.delete_env(:joseph, :fetch_gap)
      Application.delete_env(:joseph, Fake)
      File.rm_rf!(base)
      File.rm_rf!(Path.join(Paths.get(:workspaces), "app"))
      File.rm_rf!(Copy.root())
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    {task, workspace} = start(coordinator, "task-one")

    %{
      base: base,
      source: source,
      remote: remote,
      coordinator: coordinator,
      task: task,
      workspace: workspace
    }
  end

  # A sandboxed task on `branch`, with one commit of its own.
  defp start(coordinator, branch) do
    {:ok, task} =
      Tasks.start_task(coordinator, %{
        brief: "a",
        name: "task-" <> Integer.to_string(System.unique_integer([:positive])),
        workspace: %{type: "repo", repo: "app", branch: branch}
      })

    assert task.sandbox
    workspace = Workspaces.get(task.workspace_id)
    assert workspace.copy
    commit!(workspace.path, "new.txt", "work\n", "work")
    {task, workspace}
  end

  defp git(dir, args) do
    identity = ["-c", "user.name=Test", "-c", "user.email=test@example.com"]
    {output, status} = System.cmd("git", ["-C", dir] ++ identity ++ args, stderr_to_stdout: true)
    {String.trim(output), status}
  end

  defp git!(dir, args) do
    {output, 0} = git(dir, args)
    output
  end

  defp commit!(dir, file, text, message) do
    File.write!(Path.join(dir, file), text)
    git!(dir, ["add", file])
    git!(dir, ["commit", "--quiet", "-m", message])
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

  # What is checked before a push holds until it is over.
  test "a push waits for whoever holds the workspace, and then reads it again", context do
    %{task: task, workspace: workspace, remote: remote} = context
    test = self()

    holder =
      Task.async(fn ->
        Workspaces.lock(workspace, fn ->
          send(test, :held)
          receive do: (:go -> :ok)
          workspace |> Ecto.Changeset.change(branch: "another") |> Joseph.Repo.update!()
        end)
      end)

    assert_receive :held
    push = Task.async(fn -> Push.run(task, "A title", nil) end)
    refute Task.yield(push, 500)
    assert branches(remote) == ["main"]

    send(holder.pid, :go)
    Task.await(holder)
    assert {:error, {:push, _reason}} = Task.await(push, 30_000)
    assert branches(remote) == ["main"]
  end

  test "a repository that could not be put back is refused, in the server's words", context do
    path = context.workspace.path
    removing = Path.join([Copy.root(), ".removing", "app"])
    aside = Path.join(removing, Path.basename(path))
    File.mkdir_p!(removing)
    File.rename!(path, aside)
    File.chmod!(removing, 0o000)
    on_exit(fn -> File.chmod(removing, 0o700) end)
    pushed = refused(context.task)
    File.chmod!(removing, 0o700)
    assert pushed =~ "could not be put back"
    assert branches(context.remote) == ~w(main)
    assert {:ok, %{branch: "task-one"}} = Push.run(context.task, "A title", nil)
  end

  test "a repository that is put back only at the second try is pushed", context do
    %{task: task, workspace: workspace, remote: remote} = context
    aside = Path.join([Copy.root(), ".removing", "app", Path.basename(workspace.path)])
    File.mkdir_p!(Path.dirname(aside))

    # The first try is made when the lock is taken, before it is moved here.
    pushed =
      Workspaces.lock(workspace, fn ->
        File.rename!(workspace.path, aside)
        Push.run(task, "A title", nil)
      end)

    assert {:ok, %{branch: "task-one"}} = pushed
    assert branches(remote) == ~w(main task-one)
  end

  test "the task's branch goes to the remote, and nothing else does", context do
    %{task: task, workspace: workspace, remote: remote, source: source} = context
    git!(source, ["branch", "other"])
    # A branch and a tag of the task's own, beside the one it was given.
    git!(workspace.path, ["branch", "mine"])
    git!(workspace.path, ["tag", "-a", "-m", "a tag", "mine-too"])

    assert {:ok, %{branch: "task-one", remote: "origin", pr_url: nil}} =
             Push.run(task, "A title", "text")

    head = git!(workspace.path, ["rev-parse", "HEAD"])
    assert branches(remote) == ~w(main task-one)
    assert git!(remote, ["tag"]) == ""
    assert git!(remote, ["rev-parse", "task-one"]) == head

    # The listed checkout has the branch as the server took it, and none
    # of the rest.
    assert git!(source, ["rev-parse", "task-one"]) == head
    assert {_, 1} = git(source, ["rev-parse", "--verify", "--quiet", "refs/heads/mine"])
    assert git!(source, ["tag"]) == ""

    # The task's repository knows the branch is there, so the task may
    # complete.
    assert git!(workspace.path, ["rev-parse", "origin/task-one"]) == head
    assert {:ok, %{uncommitted: [], unpushed: 0}} = Workspaces.unsaved(workspace)
    assert {:ok, _task} = Tasks.complete_task(task, %{outcome: "done"})
  end

  test "a later commit is pushed by a second call",
       %{task: task, workspace: workspace} = context do
    assert {:ok, _pushed} = Push.run(task, "A title", nil)
    commit!(workspace.path, "more.txt", "more\n", "more")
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
    # The remote says which branch is its default. The checkout's record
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

  test "a push leaves the listed checkout's own branch alone when it went its own way",
       context do
    %{task: task, workspace: workspace, source: source, remote: remote} = context
    git!(source, ["checkout", "--quiet", "-b", "task-one"])
    commit!(source, "mine.txt", "the user's\n", "made in the checkout")
    git!(source, ["checkout", "--quiet", "main"])
    mine = git!(source, ["rev-parse", "task-one"])

    assert {:ok, %{note: note}} = Push.run(task, "A title", nil)
    assert note =~ "stays where it was"
    assert git!(source, ["rev-parse", "task-one"]) == mine

    assert git!(remote, ["rev-parse", "task-one"]) ==
             git!(workspace.path, ["rev-parse", "HEAD"])
  end

  test "a push says so when the task's repository could not learn of it", context do
    %{task: task, workspace: workspace, remote: remote} = context
    # The tracking ref cannot be written while there is one below it.
    git!(workspace.path, ["update-ref", "refs/remotes/origin/task-one/x", "HEAD"])
    lock = Path.join(workspace.path, ".git/refs/remotes/origin/task-one.lock")
    File.write!(lock, "")

    assert {:ok, %{note: note}} = Push.run(task, "A title", nil)
    assert note =~ "fetch_remote"
    assert branches(remote) == ~w(main task-one)
  end

  describe "which branch is pushed" do
    test "is the one the task was given, whatever its workspace's row says", context do
      %{task: task, workspace: workspace, remote: remote} = context
      git!(workspace.path, ["checkout", "--quiet", "-b", "another"])
      commit!(workspace.path, "other.txt", "other\n", "other")

      # The repository is on another branch, and the row is made to
      # agree with it. The task was given task-one all the same.
      workspace |> Ecto.Changeset.change(branch: "another") |> Joseph.Repo.update!()

      assert refused(task) =~ "no longer the one made for its branch, task-one"
      assert branches(remote) == ~w(main)
    end

    test "and only while the task's repository is on it", context do
      %{task: task, workspace: workspace, remote: remote} = context
      git!(workspace.path, ["checkout", "--quiet", "-b", "another"])

      assert refused(task) =~ "not on the task's branch"
      assert branches(remote) == ~w(main)

      git!(workspace.path, ["checkout", "--quiet", "--detach", "task-one"])
      assert refused(task) =~ "not on the task's branch"
      assert branches(remote) == ~w(main)
    end

    test "is none for a session that was given none", %{task: task, remote: remote} do
      assert refused(%{task | branch: nil}) =~ "only a sandboxed task with a branch"
      assert branches(remote) == ~w(main)
    end

    test "may have any name git takes for a branch", context do
      %{coordinator: coordinator, remote: remote} = context
      {task, workspace} = start(coordinator, "fix/+ü#1")

      assert {:ok, %{branch: "fix/+ü#1"}} = Push.run(task, "A title", nil)

      assert git!(remote, ["rev-parse", "refs/heads/fix/+ü#1"]) ==
               git!(workspace.path, ["rev-parse", "HEAD"])
    end
  end

  describe "where the push goes" do
    setup %{base: base} do
      elsewhere = Path.join(base, "elsewhere.git")
      git!(base, ["init", "--quiet", "--bare", "--initial-branch", "main", elsewhere])
      %{elsewhere: elsewhere}
    end

    test "is read in the listed checkout, whatever the task's repository names", context do
      %{task: task, workspace: workspace, remote: remote, elsewhere: elsewhere} = context
      git!(workspace.path, ["remote", "set-url", "origin", elsewhere])
      git!(workspace.path, ["remote", "set-url", "--push", "origin", elsewhere])
      git!(workspace.path, ["remote", "add", "upstream", elsewhere])

      assert {:ok, %{branch: "task-one", remote: "origin"}} = Push.run(task, "A title", "text")
      assert branches(elsewhere) == []
      assert branches(remote) == ~w(main task-one)
    end

    test "is never an address the remote keeps for pushes alone", context do
      %{task: task, source: source, remote: remote, elsewhere: elsewhere} = context
      # The default branch is asked of the address fetched from, so a
      # push to another address could land on that repository's default.
      git!(elsewhere, ["symbolic-ref", "HEAD", "refs/heads/task-one"])
      git!(source, ["config", "remote.origin.pushurl", elsewhere])

      assert refused(task) =~ "an address of its own for pushes"
      assert branches(elsewhere) == []
      assert branches(remote) == ~w(main)
    end

    test "is not an address that may hold a password or a token", context do
      %{task: task, source: source} = context

      Application.put_env(:joseph, :git_hosts, ["example.com"])
      on_exit(fn -> Application.delete_env(:joseph, :git_hosts) end)

      for url <- ["https://user:hunter2@example.com/a/b.git", "https://hunter2@example.com/a/b"] do
        git!(source, ["remote", "set-url", "origin", url])
        reason = refused(task)
        assert reason =~ "may hold a password or a token"
        refute reason =~ "hunter2"
      end
    end

    test "needs the repository to be listed still", %{task: task, remote: remote} do
      Application.put_env(:joseph, :repos, %{})

      assert refused(task) =~ "is not listed any more"
      assert branches(remote) == ~w(main)
    end

    test "is not a repository on this machine, since its hooks would run", context do
      Application.delete_env(:joseph, :git_push_local)

      assert refused(context.task) =~ "does not push to a repository on this machine"
      assert branches(context.remote) == ~w(main)
    end
  end

  test "nothing the task wrote in its repository's settings or hooks runs with the server's reach",
       context do
    %{task: task, workspace: workspace, remote: remote, base: base} = context
    # Outside the task's repository, where a program of the server's could write.
    marker = Path.join(base, "ran")
    script = Path.join(base, "script")
    File.write!(script, "#!/bin/sh\ntouch #{marker}\nexec \"$@\"\n")
    File.chmod!(script, 0o755)

    hooks = Path.join(workspace.path, ".git/hooks")
    File.mkdir_p!(hooks)

    for name <- ~w(pre-push reference-transaction post-checkout) do
      File.write!(Path.join(hooks, name), "#!/bin/sh\ntouch #{marker}\n")
      File.chmod!(Path.join(hooks, name), 0o755)
    end

    git!(workspace.path, ["config", "remote.origin.receivepack", "#{script} git-receive-pack"])
    git!(workspace.path, ["config", "remote.origin.uploadpack", "#{script} git-upload-pack"])
    git!(workspace.path, ["config", "core.sshCommand", script])
    git!(workspace.path, ["config", "core.fsmonitor", script])
    git!(workspace.path, ["config", "core.hooksPath", hooks])
    git!(workspace.path, ["config", "push.default", "matching"])
    git!(workspace.path, ["config", "remote.origin.push", "+refs/heads/*:refs/heads/*"])
    git!(workspace.path, ["config", "remote.origin.mirror", "true"])
    git!(workspace.path, ["config", "uploadpack.packObjectsHook", script])
    git!(workspace.path, ["branch", "other"])

    # The test's own git, which is not confined, has run them by now.
    assert File.exists?(marker)
    File.rm!(marker)

    assert {:ok, _pushed} = Push.run(task, "A title", nil)
    assert branches(remote) == ~w(main task-one)
    refute File.exists?(marker)

    assert {:ok, %{remote: "origin"}} = Push.fetch(task)
    refute File.exists?(marker)
  end

  test "a tag does not go with the branch, whatever the server's git is set to", context do
    %{task: task, source: source, remote: remote} = context
    # A tag of the user's on a commit the branch holds, and git told to
    # send such tags with a push.
    git!(source, ["tag", "-a", "-m", "the user's", "private-tag", "main"])

    for {name, value} <- [
          {"GIT_CONFIG_COUNT", "1"},
          {"GIT_CONFIG_KEY_0", "push.followTags"},
          {"GIT_CONFIG_VALUE_0", "true"}
        ] do
      was = System.get_env(name)
      System.put_env(name, value)
      on_exit(fn -> if was, do: System.put_env(name, was), else: System.delete_env(name) end)
    end

    assert {:ok, _pushed} = Push.run(task, "A title", nil)
    assert branches(remote) == ~w(main task-one)
    assert git!(remote, ["tag"]) == ""
  end

  describe "the policy" do
    test "keeps a repository under sandbox.no_push from being pushed", context do
      SandboxHelpers.write_policy("sandbox:\n  default: on\n  no_push: [app]")

      assert refused(context.task) =~ "sandbox.no_push"
      assert branches(context.remote) == ~w(main)
    end

    test "allows nothing once the file is gone, where the starter would", context do
      File.rm!(Joseph.Policy.path())

      assert refused(context.task) =~ "the policy could not be read"
      assert branches(context.remote) == ~w(main)
    end

    test "allows nothing while the file is empty, or is only its first line", context do
      for text <- ["", "---", "---\n---\n"] do
        File.write!(Joseph.Policy.path(), text)
        assert refused(context.task) =~ "the policy could not be read"
      end

      assert branches(context.remote) == ~w(main)
    end

    test "allows nothing with its front matter cut short", context do
      File.write!(Joseph.Policy.path(), "---\nsandbox:\n  default: on\n  no_push: [app]\n")

      assert refused(context.task) =~ "the policy could not be read"
      assert branches(context.remote) == ~w(main)
    end
  end

  test "a task with no repository of its own has nothing to push", context do
    assert {:error, {:push, reason}} = Push.run(running_session(), "A title", nil)
    assert reason =~ "only a sandboxed task with a branch and a repository of its own"

    # A worktree of the listed checkout is not one, sandboxed or not.
    SandboxHelpers.write_policy("sandbox:\n  default: off")

    {:ok, outside} =
      Tasks.start_task(context.coordinator, %{
        brief: "a",
        name: "outside",
        workspace: %{type: "repo", repo: "app", branch: "task-two"}
      })

    refute Workspaces.get(outside.workspace_id).copy
    assert refused(%{outside | sandbox: true}) =~ "a repository of its own"
    assert {:error, {:fetch, _reason}} = Push.fetch(%{outside | sandbox: true})
    assert branches(context.remote) == ~w(main)
  end

  test "goes only to an address of an approved form", context do
    for url <- ["http://github.com/example/app.git", "git://github.com/example/app.git"] do
      git!(context.source, ["remote", "set-url", "origin", url])
      assert refused(context.task) =~ "not of a plain form"
    end
  end

  # From the start to the last file: nobody has to remove anything by hand.
  test "a task that pushed its work and is archived leaves no repository", context do
    %{coordinator: coordinator, task: task, workspace: workspace, remote: remote} = context
    path = workspace.path
    File.write!(Path.join(path, ".gitignore"), "/built\n")
    File.mkdir_p!(Path.join(path, "built"))
    File.write!(Path.join(path, "built/out"), "x\n")
    File.write!(Path.join(path, ".git/opencode"), git!(path, ["rev-parse", "HEAD"]))
    git!(path, ["add", "--all"])
    git!(path, ["commit", "--quiet", "-m", "ignore what is built"])
    assert {:ok, _} = Push.run(task, "A title", nil)
    commit!(path, "new.txt", "more work\n", "more work")
    git!(path, ["diff", "origin/main"])
    assert {:ok, _} = Push.run(task, "A title", nil)
    id = git!(path, ["rev-parse", "HEAD"])

    assert {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
    assert {:ok, _} = Tasks.archive_task(coordinator, task.id)
    refute File.exists?(path)
    refute File.exists?(path <> ".given")
    assert %{removed_at: %DateTime{}} = Workspaces.get(workspace.id)
    assert git!(remote, ["rev-parse", "task-one"]) == id
  end

  test "the pull request needs a title", %{task: task} do
    assert {:error, {:push, "the pull request needs a title"}} = Push.run(task, " \n ", nil)
  end

  describe "the pull request" do
    setup %{base: base, source: source} do
      # For gh, which is told the repository's name. Nothing talks to it:
      # the checkout has a record of its default branch.
      git!(source, ["remote", "add", "github", "https://github.com/example/app.git"])
      git!(source, ["update-ref", "refs/remotes/github/main", "main"])
      git!(source, ["symbolic-ref", "refs/remotes/github/HEAD", "refs/remotes/github/main"])
      # The folder pushed to stands for the same repository.
      Application.put_env(:joseph, :git_push_local, "https://github.com/example/app.git")
      gh = Path.join(base, "gh")
      File.write!(Path.join(base, "pr-list"), "[]")

      # It lists what the file holds, until one has been made.
      File.write!(gh, """
      #!/bin/sh
      echo "$PWD: $*" >> "#{base}/gh-args"
      case "$2" in
        list) cat "#{base}/pr-list" ;;
        create) echo "Creating pull request" >&2; echo "#{@pr}" ;;
        *) echo "#{@pr}" ;;
      esac
      """)

      File.chmod!(gh, 0o755)
      Application.put_env(:joseph, :gh, gh)
      on_exit(fn -> Application.put_env(:joseph, :gh, false) end)
      :ok
    end

    defp listed(base, pulls), do: File.write!(Path.join(base, "pr-list"), Jason.encode!(pulls))

    defp pull(fields) do
      Map.merge(
        %{
          "url" => @pr,
          "headRefName" => "task-one",
          "baseRefName" => "main",
          "headRepository" => %{"name" => "app"},
          "headRepositoryOwner" => %{"login" => "example"}
        },
        fields
      )
    end

    defp created(base),
      do: length(Regex.scan(~r/pr create/, File.read!(Path.join(base, "gh-args"))))

    test "is opened against the default branch and recorded on the task", context do
      %{task: task, base: base} = context

      assert {:ok, %{pr_url: @pr, note: nil}} = Push.run(task, "--fill a\ntitle", "--web\ntext")
      assert Sessions.get_session(task.id).pr_url == @pr

      # Away from the task's repository, with the title and the text as
      # values.
      args = File.read!(Path.join(base, "gh-args"))

      assert args =~
               "/: pr create --repo github.com/example/app --head task-one --base main " <>
                 "--title=--fill a title --body=--web\ntext"

      # A second call finds the one that is open and makes no other.
      listed(base, [pull(%{})])
      assert {:ok, %{pr_url: @pr}} = Push.run(task, "Another", nil)
      assert created(base) == 1
    end

    test "that is open counts only from this branch, repository and base", context do
      %{task: task, base: base} = context
      other = "https://github.com/example/app/pull/99"

      listed(base, [
        pull(%{"url" => other, "headRefName" => "task-one-more"}),
        pull(%{"url" => other, "baseRefName" => "release"}),
        pull(%{"url" => other, "headRepositoryOwner" => %{"login" => "someone"}}),
        pull(%{"url" => other, "headRepository" => %{"name" => "fork"}}),
        pull(%{"url" => "javascript:alert(1)"})
      ])

      assert {:ok, %{pr_url: @pr}} = Push.run(task, "A title", nil)
      assert created(base) == 1

      args = File.read!(Path.join(base, "gh-args"))

      assert args =~
               "/: pr list --repo github.com/example/app --head task-one --base main --state open"

      # Owners and names are compared as GitHub compares them.
      listed(base, [pull(%{"url" => other, "headRepositoryOwner" => %{"login" => "Example"}})])
      assert {:ok, %{pr_url: ^other}} = Push.run(task, "A title", nil)
      assert created(base) == 1
    end

    test "is not looked up by a branch's name, which may be a number", context do
      %{coordinator: coordinator, base: base} = context
      {task, _workspace} = start(coordinator, "12")

      # gh would take a bare 12 for pull request 12, whoever opened it.
      assert {:ok, %{pr_url: @pr}} = Push.run(task, "A title", nil)
      args = File.read!(Path.join(base, "gh-args"))
      refute args =~ "pr view"
      assert args =~ "pr list --repo github.com/example/app --head 12 --base main"
      assert created(base) == 1
    end

    test "is for the listed repository, whatever the task's repository names", context do
      %{task: task, workspace: workspace, base: base} = context
      git!(workspace.path, ["remote", "add", "github", "https://github.com/example/other.git"])
      git!(workspace.path, ["remote", "add", "upstream", "https://github.com/example/other.git"])

      assert {:ok, %{pr_url: @pr}} = Push.run(task, "A title", "text")
      args = File.read!(Path.join(base, "gh-args"))
      assert args =~ "pr create --repo github.com/example/app --head task-one --base main "
      refute args =~ "example/other"
    end

    test "is not opened for a remote whose address names no repository", context do
      %{task: task, base: base, remote: remote} = context
      Application.put_env(:joseph, :git_push_local, "https://github.example.org/x")

      assert {:ok, %{pr_url: nil, note: note}} = Push.run(task, "A title", nil)
      assert note =~ "none here"
      assert branches(remote) == ~w(main task-one)
      refute File.exists?(Path.join(base, "gh-args"))
    end

    test "from a fork names the fork's owner", context do
      Application.put_env(:joseph, :git_push_local, "git@github.com:someone/app.git")
      assert {:ok, %{pr_url: @pr}} = Push.run(context.task, "A title", nil)

      assert File.read!(Path.join(context.base, "gh-args")) =~
               "pr create --repo github.com/example/app --head someone:task-one --base main"
    end

    # A repository of the same owner and name on another host is another
    # repository, and gh's own default host may be that one.
    test "is never on another host than the one pushed to", context do
      %{task: task, base: base} = context
      Application.put_env(:joseph, :git_push_local, "https://git.example.org/example/app.git")
      assert {:ok, %{pr_url: nil, note: note}} = Push.run(task, "A title", nil)
      assert note =~ "none here"
      refute File.exists?(Path.join(base, "gh-args"))
    end

    test "with an address on another host is not taken for the task's", context do
      %{task: task, base: base} = context
      listed(base, [pull(%{"url" => "https://git.example.org/example/app/pull/3"})])
      assert {:ok, %{pr_url: @pr}} = Push.run(task, "A title", nil)
      assert created(base) == 1

      listed(base, [])
      gh = Path.join(base, "gh")
      File.write!(gh, String.replace(File.read!(gh), @pr, "https://git.example.org/a/b/pull/3"))
      assert {:ok, %{pr_url: nil, note: note}} = Push.run(task, "A title", nil)
      assert note =~ "gh opened a pull request"
      assert note =~ "not on the remote's host"
    end

    test "is left out where the policy has tasks end with a push", %{task: task, base: base} do
      SandboxHelpers.write_policy("sandbox:\n  default: on\nworkspaces:\n  repo_finish: push")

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

  describe "fetch/1" do
    test "brings the task's repository what the remote has since got", context do
      %{task: task, workspace: workspace, source: source, remote: remote, base: base} = context
      # Someone else pushes to the remote.
      other = Path.join(base, "other")
      git!(base, ["clone", "--quiet", remote, other])
      commit!(other, "theirs.txt", "theirs\n", "theirs")
      git!(other, ["push", "--quiet", "origin", "main"])
      there = git!(remote, ["rev-parse", "main"])

      # The task's own git cannot reach the remote from inside, and here
      # it is never asked to.
      refute git!(workspace.path, ["rev-parse", "origin/main"]) == there

      assert {:ok, %{remote: "origin", asked: true}} = Push.fetch(task)
      assert git!(workspace.path, ["rev-parse", "origin/main"]) == there
      assert git!(source, ["rev-parse", "refs/joseph/remote/origin/heads/main"]) == there

      # The task's branch and files stay as they were.
      assert git!(workspace.path, ["rev-parse", "--abbrev-ref", "HEAD"]) == "task-one"
      assert File.exists?(Path.join(workspace.path, "new.txt"))
    end

    test "does not ask the remote again moments later", context do
      %{task: task, workspace: workspace, remote: remote, base: base} = context
      Application.put_env(:joseph, :fetch_gap, 60_000)
      :persistent_term.erase({Push, :fetched, "app"})
      on_exit(fn -> :persistent_term.erase({Push, :fetched, "app"}) end)

      assert {:ok, %{asked: true}} = Push.fetch(task)

      other = Path.join(base, "other")
      git!(base, ["clone", "--quiet", remote, other])
      commit!(other, "theirs.txt", "theirs\n", "theirs")
      git!(other, ["push", "--quiet", "origin", "main"])

      assert {:ok, %{asked: false}} = Push.fetch(task)

      refute git!(workspace.path, ["rev-parse", "origin/main"]) ==
               git!(remote, ["rev-parse", "main"])
    end

    test "does not ask a remote that failed again moments later either", context do
      %{task: task, remote: remote} = context
      Application.put_env(:joseph, :fetch_gap, 60_000)
      :persistent_term.erase({Push, :fetched, "app"})
      on_exit(fn -> :persistent_term.erase({Push, :fetched, "app"}) end)

      File.rename!(remote, remote <> ".away")
      assert {:error, {:fetch, reason}} = Push.fetch(task)

      # It is back, and the answer is still the one from before.
      File.rename!(remote <> ".away", remote)
      assert Push.fetch(task) == {:error, {:fetch, reason}}

      Application.put_env(:joseph, :fetch_gap, 0)
      assert {:ok, %{asked: true}} = Push.fetch(task)
    end

    test "says in the server's words why nothing was fetched", %{task: task} do
      Application.put_env(:joseph, :repos, %{})
      assert {:error, {:fetch, reason}} = Push.fetch(task)
      assert reason =~ "is not listed any more"
    end
  end

  describe "the tools" do
    test "are listed for a sandboxed task with a branch and for no other", %{task: task} do
      names = fn caller -> caller |> Tools.list() |> Enum.map(& &1.name) end

      for tool <- ~w(push_branch fetch_remote) do
        assert tool in names.(task)
        refute tool in names.(%{task | sandbox: false})
        refute tool in names.(%{task | branch: nil})
      end

      outside = %{task | sandbox: false}
      assert Tools.call(outside, "push_branch", %{"title" => "A title"}) == :unknown_tool
      assert Tools.call(outside, "fetch_remote", %{}) == :unknown_tool
    end

    test "push and fetch, and say in the server's words why they did not", context do
      %{task: task, remote: remote} = context

      assert {:ok, %{fetched: true, remote: "origin"}} = Tools.call(task, "fetch_remote", %{})

      assert {:ok, %{pushed: true, branch: "task-one", remote: "origin"} = result} =
               Tools.call(task, "push_branch", %{"title" => "A title"})

      refute Map.has_key?(result, :pr_url)
      assert branches(remote) == ~w(main task-one)

      SandboxHelpers.write_policy("sandbox:\n  default: on\n  no_push: [app]")

      assert {:error, "the branch was not pushed: the policy keeps" <> _} =
               Tools.call(task, "push_branch", %{"title" => "A title"})

      Application.put_env(:joseph, :repos, %{})

      assert {:error, "nothing was fetched: " <> _} = Tools.call(task, "fetch_remote", %{})
    end
  end
end
