defmodule Joseph.GitModesTest do
  # The three git modes of a repository, and the direct lane, which works in
  # the listed checkout itself. Works on real git repositories in the
  # temporary directory: a bare one as the remote, the listed checkout, and
  # a second clone that plays another writer.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness
  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.Policy
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  setup do
    stop_sessions_on_exit()

    base = Path.join(System.tmp_dir!(), "joseph-test/modes-#{System.unique_integer([:positive])}")
    remote = Path.join(base, "remote.git")
    source = Path.join(base, "source")
    other = Path.join(base, "other")

    File.mkdir_p!(base)
    git!(base, ["init", "--quiet", "--bare", "--initial-branch", "main", remote])
    git!(base, ["clone", "--quiet", remote, source])
    identify(source)
    git!(source, ["checkout", "--quiet", "-b", "main"])
    File.write!(Path.join(source, "log.txt"), "one\n")
    git!(source, ["add", "log.txt"])
    git!(source, ["commit", "--quiet", "-m", "first"])
    git!(source, ["push", "--quiet", "-u", "origin", "main"])
    git!(source, ["remote", "set-head", "origin", "main"])

    git!(base, ["clone", "--quiet", remote, other])
    identify(other)

    # A bare path, which is how every repository was listed before there
    # were modes.
    Application.put_env(:joseph, :repos, %{"app" => source})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(base)
      File.rm_rf!(Path.join(Paths.get(:workspaces), "app"))
      File.rm_rf!(Paths.get(:config))
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    %{base: base, remote: remote, source: source, other: other, coordinator: coordinator}
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp git(dir, args), do: System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

  defp identify(dir) do
    git!(dir, ["config", "user.name", "Test"])
    git!(dir, ["config", "user.email", "test@example.com"])
  end

  # Lists the repository with `mode`, or as a bare path when it is `nil`,
  # which is how every repository was listed before there were modes.
  defp repos(mode) do
    source = Workspaces.repo_path("app")
    entry = if mode, do: %{path: source, mode: mode}, else: source
    Application.put_env(:joseph, :repos, %{"app" => entry})
  end

  defp policy(front_matter) do
    File.mkdir_p!(Paths.get(:config))
    File.write!(Policy.path(), "---\n#{front_matter}\n---\n")
  end

  defp workspace(spec), do: Map.merge(%{type: "repo", repo: "app"}, spec)

  defp start(coordinator, spec \\ %{}, name \\ "task-one") do
    Tasks.delegate(coordinator, %{brief: "the brief", name: name, workspace: workspace(spec)})
  end

  # Starts a task on the direct lane and waits until its checkout has been
  # made ready, or has been found not to be.
  defp direct_task(coordinator, name \\ "log-entry") do
    {:ok, %{task: task}} = start(coordinator, %{lane: "direct"}, name)
    task = settled(task)
    {task, Workspaces.get(task.workspace_id)}
  end

  defp settled(task) do
    wait_for(fn ->
      session = Sessions.get_session(task.id)
      session.status not in ["queued", "starting"] && session
    end)
  end

  defp wait_for(fun, tries \\ 400) do
    case fun.() do
      falsy when falsy in [nil, false] and tries > 0 ->
        Process.sleep(25)
        wait_for(fun, tries - 1)

      result ->
        result
    end
  end

  defp commit(dir, file, text \\ "work\n") do
    File.write!(Path.join(dir, file), text)
    git!(dir, ["add", file])
    git!(dir, ["commit", "--quiet", "-m", "add " <> file])
  end

  # Another writer pushes to the default branch behind Joseph's back.
  defp push_from_elsewhere(%{other: other}, file) do
    git!(other, ["pull", "--quiet", "origin", "main"])
    commit(other, file)
    git!(other, ["push", "--quiet", "origin", "HEAD:main"])
  end

  defp remote_files(%{remote: remote}),
    do: remote |> git!(["ls-tree", "--name-only", "main"]) |> String.split("\n")

  defp events(session, type) do
    for %{type: ^type, payload: payload} <- Sessions.list_events(session.id), do: payload
  end

  defp reports(coordinator, type) do
    coordinator.id
    |> Sessions.list_inputs()
    |> Enum.map(&Jason.decode!(&1.body))
    |> Enum.filter(&(&1["type"] == type))
    |> Enum.map(& &1["payload"])
  end

  defp tasks, do: Tasks.list_tasks()

  describe "configuration" do
    test "a repository listed as a path still loads, and is mixed", %{source: source} do
      assert Application.get_env(:joseph, :repos) == %{"app" => source}
      assert Workspaces.repo_path("app") == source
      assert Workspaces.repo_mode("app") == "mixed"
      assert Workspaces.repos() == [%{name: "app", mode: "mixed"}]
    end

    test "a repository can name its mode", %{source: source} do
      for mode <- Workspaces.modes() do
        repos(mode)
        assert Workspaces.repo_path("app") == source
        assert Workspaces.repo_mode("app") == mode
      end
    end

    test "the policy's git_mode is for repositories that name none" do
      assert {:ok, %Policy{git_mode: "mixed"}} = Policy.parse("Just guidance.\n")

      assert {:ok, %Policy{git_mode: "branch"}} =
               Policy.parse("---\nworkspaces:\n  git_mode: branch\n---\n")

      assert {:error, {:invalid_policy, [problem]}} =
               Policy.parse("---\nworkspaces:\n  git_mode: trunk\n---\n")

      assert problem =~ "workspaces.git_mode must be one of branch, direct, mixed"

      policy("workspaces:\n  git_mode: branch")
      assert Workspaces.repo_mode("app") == "branch"

      repos("direct")
      assert Workspaces.repo_mode("app") == "direct"
    end

    test "the environment lists repositories with or without modes" do
      on_exit(fn ->
        System.delete_env("JOSEPH_REPOS")
        System.delete_env("JOSEPH_REPO_MODES")
      end)

      read = fn ->
        "config/runtime.exs" |> Config.Reader.read!(env: :dev) |> get_in([:joseph, :repos])
      end

      # The form there was before modes.
      System.put_env("JOSEPH_REPOS", "app=/srv/app:log=/srv/log")
      System.delete_env("JOSEPH_REPO_MODES")

      assert read.() == %{
               "app" => %{path: "/srv/app", mode: nil},
               "log" => %{path: "/srv/log", mode: nil}
             }

      System.put_env("JOSEPH_REPO_MODES", "log=direct")

      assert read.() == %{
               "app" => %{path: "/srv/app", mode: nil},
               "log" => %{path: "/srv/log", mode: "direct"}
             }

      System.put_env("JOSEPH_REPO_MODES", "log=trunk")
      assert_raise RuntimeError, ~r/branch, direct or mixed/, read

      System.put_env("JOSEPH_REPO_MODES", "elsewhere=direct")
      assert_raise RuntimeError, ~r/JOSEPH_REPOS does not list/, read
    end

    test "Joseph can list the repositories and their modes",
         %{coordinator: coordinator} do
      assert {:ok, %{repos: [repo]}} = Tools.call(coordinator, "list_repos", %{})

      assert repo == %{
               name: "app",
               mode: "mixed",
               lanes: ["branch", "direct"],
               default_lane: "branch"
             }

      repos("direct")
      assert {:ok, %{repos: [repo]}} = Tools.call(coordinator, "list_repos", %{})
      assert repo == %{name: "app", mode: "direct", lanes: ["direct"], default_lane: "direct"}

      repos("branch")
      assert {:ok, %{repos: [repo]}} = Tools.call(coordinator, "list_repos", %{})
      assert repo == %{name: "app", mode: "branch", lanes: ["branch"], default_lane: "branch"}
    end
  end

  describe "mixed" do
    test "a task gets a branch of its own when Joseph names no lane",
         %{coordinator: coordinator} do
      assert {:ok, %{task: task, decision: "started"}} = start(coordinator)

      assert %Workspace{lane: nil, branch: "task-one", path: path} =
               Workspaces.get(task.workspace_id)

      assert git!(path, ["symbolic-ref", "--short", "HEAD"]) == "task-one"
      assert path == Path.join(Workspaces.worktrees_dir("app"), Path.basename(path))
    end

    test "Joseph can ask for either lane", %{coordinator: coordinator, source: source} do
      assert {:ok, %{task: task}} = start(coordinator, %{lane: "branch"})
      assert %Workspace{lane: nil, branch: "task-one"} = Workspaces.get(task.workspace_id)

      {task, workspace} = direct_task(coordinator)
      assert task.status == "running"
      assert %Workspace{lane: "direct", branch: "main"} = workspace
      assert workspace.path == source
    end

    test "the direct lane takes no branch, and no lane is called anything else",
         %{coordinator: coordinator} do
      assert {:error, :branch_on_direct_lane} =
               start(coordinator, %{lane: "direct", branch: "side"})

      assert {:error, {:invalid_lane, "trunk"}} = start(coordinator, %{lane: "trunk"})
      assert tasks() == []
    end

    test "a task branch cannot be the default branch", %{coordinator: coordinator} do
      assert {:error, {:default_branch, "app", "main"}} = start(coordinator, %{branch: "main"})
      assert tasks() == []

      assert {:error, message} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "a",
                 "workspace" => %{"type" => "repo", "repo" => "app", "branch" => "main"}
               })

      assert message =~ "main is the default branch of app"
    end

    test "a task says which lane it is on and what mode its repository has",
         %{coordinator: coordinator} do
      {:ok, %{task: branch}} = start(coordinator)
      {direct, _workspace} = direct_task(coordinator)

      assert {:ok, %{task: %{workspace: workspace}}} =
               Tools.call(coordinator, "get_task", %{"task_id" => branch.id})

      assert %{lane: "branch", mode: "mixed", branch: "task-one"} = workspace

      assert {:ok, %{task: %{workspace: workspace, pr_url: nil}}} =
               Tools.call(coordinator, "get_task", %{"task_id" => direct.id})

      assert %{lane: "direct", mode: "mixed", branch: "main"} = workspace
    end
  end

  describe "branch" do
    setup do
      repos("branch")
    end

    test "every task gets a branch of its own", %{coordinator: coordinator} do
      assert {:ok, %{task: task, decision: "started"}} = start(coordinator)
      assert %Workspace{lane: nil, branch: "task-one"} = Workspaces.get(task.workspace_id)

      assert {:ok, %{task: task}} = start(coordinator, %{lane: "branch", branch: "two"})
      assert %Workspace{lane: nil, branch: "two"} = Workspaces.get(task.workspace_id)
    end

    test "a fetch the server refuses is told to the task and to Joseph",
         %{coordinator: coordinator, source: source} = context do
      push_from_elsewhere(context, "new.txt")
      git!(source, ["remote", "set-url", "origin", "https://host.invalid/app.git"])
      refused = "the remote's host is not one the server fetches from (gitHosts)"

      assert {:ok, %{task: task, fetch_refused: ^refused}} = start(coordinator)

      assert [brief] = Enum.map(Sessions.list_inputs(task.id), & &1.body)
      assert brief =~ "the brief"
      assert brief =~ "because #{refused}. The branch starts from what was last fetched"

      # The branch is cut from what was last fetched, as before.
      workspace = Workspaces.get(task.workspace_id)
      refute File.exists?(Path.join(workspace.path, "new.txt"))
      assert File.exists?(Path.join(workspace.path, "log.txt"))

      assert {:ok, %{fetch_refused: ^refused}} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "a",
                 "workspace" => %{"type" => "repo", "repo" => "app", "branch" => "two"}
               })
    end

    # With the fetch refused and nothing in the checkout naming the
    # remote's default branch, a task asking for that branch would get it.
    test "no task gets a branch when the remote's default cannot be found",
         %{coordinator: coordinator, source: source} do
      git!(source, ["remote", "set-url", "origin", "https://host.invalid/app.git"])
      git!(source, ["symbolic-ref", "--delete", "refs/remotes/origin/HEAD"])
      # So that git itself would let a worktree have the default branch.
      git!(source, ["checkout", "--quiet", "-b", "elsewhere"])

      for branch <- ["main", "two"] do
        assert {:error, {:default_unknown, "app", reason}} =
                 start(coordinator, %{lane: "branch", branch: branch})

        assert reason =~ "not one the server fetches from (gitHosts)"
        assert Workspaces.explain({:default_unknown, "app", reason}) =~ "because #{reason}"
      end

      assert Workspaces.explain({:default_unknown, "app"}) =~
               "git remote set-head <remote> --auto"
    end

    # The checkout does not record the default branch, and a ref of its own
    # is in the way of the remote's, so the fetch fails on this side.
    test "a remote that answers is asked for its default branch after a failed fetch",
         %{coordinator: coordinator, source: source} do
      git!(source, ["symbolic-ref", "--delete", "refs/remotes/origin/HEAD"])
      git!(source, ["update-ref", "-d", "refs/remotes/origin/main"])
      git!(source, ["update-ref", "refs/remotes/origin/main/x", "HEAD"])

      {result, _log} = ExUnit.CaptureLog.with_log(fn -> start(coordinator) end)
      assert {:ok, %{fetch_failed: "of a problem the server does not recognise"}} = result

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          start(coordinator, %{lane: "branch", branch: "main"})
        end)

      assert {:error, {:default_branch, "app", "main"}} = result
    end

    test "a remote that could not be reached is not asked again",
         %{coordinator: coordinator, source: source, base: base} do
      asked = Path.join(base, "asked")
      ssh = Path.join(base, "ssh")

      File.write!(ssh, """
      #!/bin/sh
      case "$*" in *-G*) exit 0 ;; esac
      echo connect >> '#{asked}'
      echo 'ssh: connect to host h.example port 22: Connection refused' >&2
      exit 255
      """)

      File.chmod!(ssh, 0o755)
      old = {System.get_env("GIT_SSH_COMMAND"), Application.get_env(:joseph, :git_hosts)}

      on_exit(fn ->
        {command, hosts} = old
        if command, do: System.put_env("GIT_SSH_COMMAND", command)
        unless command, do: System.delete_env("GIT_SSH_COMMAND")
        if hosts, do: Application.put_env(:joseph, :git_hosts, hosts)
        unless hosts, do: Application.delete_env(:joseph, :git_hosts)
      end)

      System.put_env("GIT_SSH_COMMAND", ssh)
      Application.put_env(:joseph, :git_hosts, ["h.example"])
      git!(source, ["remote", "set-url", "origin", "h.example:app.git"])
      git!(source, ["symbolic-ref", "--delete", "refs/remotes/origin/HEAD"])

      {result, _log} = ExUnit.CaptureLog.with_log(fn -> start(coordinator) end)

      assert {:error, {:default_unknown, "app", reason}} = result
      assert reason == "the remote could not be reached, or did not answer in time"
      assert File.read!(asked) == "connect\n"
    end

    # A task can write the repository's configuration, so what it wrote
    # must not come back in the server's words.
    test "a refusal for the remote's name holds nothing of the repository's",
         %{coordinator: coordinator, source: source} do
      git!(source, ["remote", "rename", "origin", "x,made-up-words"])

      assert {:ok, %{task: task, fetch_refused: refused}} = start(coordinator)
      assert refused == "the server does not fetch from a remote with such a name"
      assert [brief] = Enum.map(Sessions.list_inputs(task.id), & &1.body)
      assert brief =~ "because #{refused}."
      refute brief =~ "made-up-words"
    end

    test "a repository git does not read is refused in the server's words",
         %{coordinator: coordinator, source: source} do
      git!(source, ["config", "core.repositoryformatversion", "1"])
      git!(source, ["config", "extensions.made-up-words.x", "1"])

      {result, _log} = ExUnit.CaptureLog.with_log(fn -> start(coordinator) end)
      assert {:error, {:git, reason}} = result
      assert reason == "git does not read the repository's configuration"
    end

    test "a fetch that fails is told to the task and to Joseph, in the server's words",
         %{coordinator: coordinator} = context do
      push_from_elsewhere(context, "new.txt")
      gone = Path.join(context.base, "made-up-words.git")
      git!(context.source, ["remote", "set-url", "origin", gone])

      {result, log} = ExUnit.CaptureLog.with_log(fn -> start(coordinator) end)
      assert {:ok, %{task: task, fetch_failed: reason} = result} = result
      assert reason == "of a problem the server does not recognise"
      refute Map.has_key?(result, :fetch_refused)
      assert log =~ "could not fetch in #{context.source}, because #{reason}"
      refute log =~ "made-up-words"

      assert [brief] = Enum.map(Sessions.list_inputs(task.id), & &1.body)
      assert brief =~ "could not from the repository's remote, because #{reason}. The branch"
      refute brief =~ "made-up-words"

      # The branch is cut from what was last fetched.
      workspace = Workspaces.get(task.workspace_id)
      refute File.exists?(Path.join(workspace.path, "new.txt"))
      assert File.exists?(Path.join(workspace.path, "log.txt"))

      assert {:ok, %{fetch_failed: ^reason}} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "a",
                 "workspace" => %{"type" => "repo", "repo" => "app", "branch" => "two"}
               })
    end

    test "a fetch that works is not mentioned", %{coordinator: coordinator} do
      assert {:ok, %{task: task} = result} = start(coordinator)
      refute Map.has_key?(result, :fetch_failed)
      assert [brief] = Enum.map(Sessions.list_inputs(task.id), & &1.body)
      refute brief =~ "fetch"
    end

    test "a request for the direct lane is refused, and nothing starts",
         %{coordinator: coordinator} do
      assert {:error, {:lane_closed, "app", "direct", "branch"}} =
               start(coordinator, %{lane: "direct"})

      assert tasks() == []
      assert Workspaces.list() == []

      assert {:error, message} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "a",
                 "workspace" => %{"type" => "repo", "repo" => "app", "lane" => "direct"}
               })

      assert message =~ "the repository app is in git mode branch"
      assert message =~ "Nothing was started"
      assert tasks() == []
    end

    test "the policy's git_mode closes the direct lane the same way",
         %{coordinator: coordinator} do
      repos(nil)
      policy("workspaces:\n  git_mode: branch")

      assert {:error, {:lane_closed, "app", "direct", "branch"}} =
               start(coordinator, %{lane: "direct"})
    end
  end

  describe "direct" do
    setup do
      repos("direct")
    end

    test "every task takes the direct lane", %{coordinator: coordinator} do
      assert {:ok, %{task: task, decision: "started"}} = start(coordinator)
      assert %Session{status: "running"} = settled(task)
      assert %Workspace{lane: "direct", branch: "main"} = Workspaces.get(task.workspace_id)
    end

    test "a request for a task branch is refused, and nothing starts",
         %{coordinator: coordinator} do
      assert {:error, {:lane_closed, "app", "branch", "direct"}} =
               start(coordinator, %{lane: "branch"})

      assert {:error, {:lane_closed, "app", "branch", "direct"}} =
               start(coordinator, %{branch: "side"})

      assert tasks() == []

      assert {:error, message} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "a",
                 "workspace" => %{"type" => "repo", "repo" => "app", "branch" => "side"}
               })

      assert message =~ "the repository app is in git mode direct"
      assert message =~ "there are no task branches"
    end
  end

  describe "the direct lane's checkout" do
    test "is the listed checkout itself, with no clone of Joseph's",
         %{coordinator: coordinator, source: source} do
      {task, workspace} = direct_task(coordinator)

      assert task.status == "running"
      assert workspace.path == source
      assert git!(source, ["symbolic-ref", "--short", "HEAD"]) == "main"
      refute File.exists?(Path.join([Paths.get(:workspaces), "app", "direct"]))

      assert [%{"branch" => "main", "path" => ^source}] = events(task, "workspace_prepared")

      context = Harness.context(task)
      assert context.cwd == source
      assert context.trust_dir == source
    end

    test "is brought forward to what the remote has before the task starts",
         %{coordinator: coordinator, source: source} = context do
      push_from_elsewhere(context, "elsewhere.txt")
      refute File.exists?(Path.join(source, "elsewhere.txt"))

      {task, _workspace} = direct_task(coordinator)
      assert task.status == "running"
      assert File.exists?(Path.join(source, "elsewhere.txt"))

      # The next task brings it forward again.
      {:ok, _} = Tasks.complete_task(task, %{outcome: "read"})
      push_from_elsewhere(context, "later.txt")

      {second, again} = direct_task(coordinator, "second")
      assert second.status == "running"
      assert again.path == source
      assert File.exists?(Path.join(source, "later.txt"))
      assert git!(source, ["status", "--porcelain"]) == ""
    end

    test "uses the checkout's own remote, whatever it is called",
         %{coordinator: coordinator, source: source} = context do
      git!(source, ["remote", "rename", "origin", "upstream"])
      push_from_elsewhere(context, "elsewhere.txt")

      {task, workspace} = direct_task(coordinator)
      assert task.status == "running"
      assert workspace.branch == "main"
      assert File.exists?(Path.join(source, "elsewhere.txt"))
      assert Harness.context(task).instructions =~ "git push upstream main"

      commit(source, "entry.txt")

      assert {:error, message} = Tools.call(task, "complete_task", %{"outcome" => "done"})
      assert message =~ "git push upstream main"
      assert message =~ "git pull --rebase upstream main"

      git!(source, ["push", "--quiet", "upstream", "main"])
      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
      assert "entry.txt" in remote_files(context)
    end

    test "is kept when its task is archived", %{coordinator: coordinator, source: source} do
      {task, workspace} = direct_task(coordinator)
      {:ok, _} = Tasks.complete_task(task, %{outcome: "read"})
      {:ok, _} = Tasks.archive_task(coordinator, task.id)

      assert File.dir?(workspace.path)
      assert Workspaces.release(workspace) == {:kept, :direct}
      assert File.dir?(Path.join(source, ".git"))
      assert File.read!(Path.join(source, "log.txt")) == "one\n"
      assert %Workspace{removed_at: nil} = Workspaces.get(workspace.id)
      assert Workspaces.sweep() == []
      assert events(task, "workspace_removed") == []
    end

    test "needs a remote", %{coordinator: coordinator, source: source} do
      git!(source, ["remote", "remove", "origin"])

      assert {:error, {:no_remote, "app"}} = start(coordinator, %{lane: "direct"})
      assert tasks() == []
    end
  end

  describe "one task at a time on the direct lane" do
    test "a second request goes to the task already there", %{coordinator: coordinator} do
      {first, workspace} = direct_task(coordinator)

      assert {:ok, %{task: joined, decision: "joined", rule: "delegation.when_busy=queue"}} =
               start(coordinator, %{lane: "direct"}, "second")

      assert joined.id == first.id
      assert [_one] = tasks()
      assert [%Workspace{id: id}] = Workspaces.list()
      assert id == workspace.id
    end

    test "when_busy: ask turns the second request back", %{coordinator: coordinator} do
      policy("delegation:\n  when_busy: ask")
      {first, _workspace} = direct_task(coordinator)

      assert {:ok, %{task: busy, decision: "ask"}} =
               start(coordinator, %{lane: "direct"}, "second")

      assert busy.id == first.id
      assert [_one] = tasks()
    end

    test "reuse: new makes the second wait, and it starts from what the first pushed",
         %{coordinator: coordinator} = context do
      policy("delegation:\n  reuse: new")
      {first, workspace} = direct_task(coordinator)

      assert {:ok, %{task: second, decision: "queued", rule: "delegation.reuse=new"}} =
               start(coordinator, %{lane: "direct"}, "second")

      assert second.id != first.id
      assert second.workspace_id == workspace.id
      assert Sessions.get_session(second.id).status == "queued"

      commit(workspace.path, "first.txt")
      git!(workspace.path, ["push", "--quiet", "origin", "main"])
      push_from_elsewhere(context, "elsewhere.txt")
      {:ok, _} = Tasks.complete_task(first, %{outcome: "done"})

      assert %Session{status: "running"} = settled(second)
      assert File.exists?(Path.join(workspace.path, "first.txt"))
      assert File.exists?(Path.join(workspace.path, "elsewhere.txt"))
      assert [_one] = Workspaces.list()
    end

    test "a task on a branch is not held up by one on the direct lane",
         %{coordinator: coordinator} do
      {_direct, _workspace} = direct_task(coordinator)
      assert {:ok, %{task: task, decision: "started"}} = start(coordinator, %{}, "side")
      assert %Workspace{lane: nil, branch: "side"} = Workspaces.get(task.workspace_id)
    end
  end

  describe "a direct checkout that is not as a finished task leaves it" do
    # A task that failed and left `leave` behind, then a second task.
    defp after_a_failed_task(coordinator, leave) do
      {first, workspace} = direct_task(coordinator)
      leave.(workspace.path)
      {:ok, _} = Tasks.fail_task(first, "gave up")

      {second, _workspace} = direct_task(coordinator, "second")
      {second, workspace}
    end

    test "files that are not committed fail the next task and are left alone",
         %{coordinator: coordinator} = context do
      {second, workspace} =
        after_a_failed_task(coordinator, fn path ->
          File.write!(Path.join(path, "log.txt"), "one\nhalf an entry\n")
          File.write!(Path.join(path, "stray.txt"), "stray\n")
          push_from_elsewhere(context, "elsewhere.txt")
        end)

      assert second.status == "failed"
      assert [%{"reason" => reason}] = events(second, "workspace_not_ready")
      assert reason =~ "2 files with changes that are not committed"
      assert reason =~ "log.txt"
      assert reason =~ "stray.txt"
      assert reason =~ workspace.path
      assert reason =~ "nothing was changed"

      # Joseph hears why, in the same words, once the ending is finished.
      assert Enum.any?(1..200, fn _ ->
               reason in Enum.map(reports(coordinator, "task_failed"), & &1["reason"]) ||
                 Process.sleep(10) != :ok
             end)

      # Nothing was overwritten, discarded or brought forward.
      assert File.read!(Path.join(workspace.path, "log.txt")) == "one\nhalf an entry\n"
      assert File.read!(Path.join(workspace.path, "stray.txt")) == "stray\n"
      refute File.exists?(Path.join(workspace.path, "elsewhere.txt"))
      assert events(second, "harness_started") == []
    end

    test "commits that were never pushed fail the next task and stay",
         %{coordinator: coordinator} = context do
      {second, workspace} =
        after_a_failed_task(coordinator, fn path -> commit(path, "unpushed.txt") end)

      assert second.status == "failed"
      assert [%{"reason" => reason}] = events(second, "workspace_not_ready")
      assert reason =~ "1 commit on main that the remote does not have"
      assert git!(workspace.path, ["log", "--format=%s", "-1"]) == "add unpushed.txt"
      refute "unpushed.txt" in remote_files(context)
    end

    test "commits that diverge from the remote fail the next task and stay",
         %{coordinator: coordinator} = context do
      {second, workspace} =
        after_a_failed_task(coordinator, fn path ->
          commit(path, "unpushed.txt")
          push_from_elsewhere(context, "elsewhere.txt")
        end)

      assert second.status == "failed"
      assert [%{"reason" => reason}] = events(second, "workspace_not_ready")
      assert reason =~ "1 commit on main that the remote does not have"
      assert git!(workspace.path, ["log", "--format=%s", "-1"]) == "add unpushed.txt"
      refute File.exists?(Path.join(workspace.path, "elsewhere.txt"))
    end

    test "another branch checked out fails the next task", %{coordinator: coordinator} do
      {second, workspace} =
        after_a_failed_task(coordinator, fn path ->
          git!(path, ["checkout", "--quiet", "-b", "side"])
        end)

      assert second.status == "failed"
      assert [%{"reason" => reason}] = events(second, "workspace_not_ready")
      assert reason =~ "the branch side checked out, where main should be"
      assert git!(workspace.path, ["symbolic-ref", "--short", "HEAD"]) == "side"
    end

    test "the lane works again once the checkout has been put right",
         %{coordinator: coordinator} do
      {second, workspace} =
        after_a_failed_task(coordinator, fn path ->
          File.write!(Path.join(path, "stray.txt"), "stray\n")
        end)

      assert second.status == "failed"
      File.rm!(Path.join(workspace.path, "stray.txt"))

      {third, _workspace} = direct_task(coordinator, "third")
      assert third.status == "running"
    end

    test "a remote that cannot be reached fails the task",
         %{coordinator: coordinator} = context do
      {first, workspace} = direct_task(coordinator)
      {:ok, _} = Tasks.complete_task(first, %{outcome: "read"})
      File.rename!(context.remote, context.remote <> ".gone")

      {second, _workspace} = direct_task(coordinator, "second")
      assert second.status == "failed"
      assert [%{"reason" => reason}] = events(second, "workspace_not_ready")
      assert reason =~ "could not bring the checkout of the default branch at #{workspace.path}"
      assert reason =~ "It did not fetch, because of a problem the server does not recognise"
      refute reason =~ context.remote
    end
  end

  describe "finishing on the direct lane" do
    test "work that is committed and pushed to the default branch completes, with no pull request",
         %{coordinator: coordinator} = context do
      {task, workspace} = direct_task(coordinator)
      commit(workspace.path, "entry.txt")
      git!(workspace.path, ["push", "--quiet", "origin", "main"])

      assert {:ok, %Session{status: "completed", pr_url: nil}} =
               Tasks.complete_task(task, %{
                 outcome: "logged",
                 pr_url: "https://github.com/example/app/pull/3"
               })

      assert "entry.txt" in remote_files(context)
      # A report leaves out a field with nothing in it.
      assert [payload] = reports(coordinator, "task_completed")
      refute Map.has_key?(payload, "pr_url")
      refute Map.has_key?(payload, "work_at_risk")
      assert events(task, "completion_refused") == []
    end

    test "changes that are not committed stop it", %{coordinator: coordinator} do
      {task, workspace} = direct_task(coordinator)
      File.write!(Path.join(workspace.path, "log.txt"), "one\ntwo\n")

      assert {:error, {:work_not_saved, details}} = Tasks.complete_task(task, %{outcome: "done"})
      assert %{lane: "direct", branch: "main", uncommitted: ["log.txt"], unpushed: 0} = details
      assert Sessions.get_session(task.id).status == "running"
      assert [_refusal] = events(task, "completion_refused")
    end

    test "commits that are not pushed stop it, and the worker is told what to do",
         %{coordinator: coordinator} do
      {task, workspace} = direct_task(coordinator)
      commit(workspace.path, "entry.txt")

      assert {:error, {:work_not_saved, %{lane: "direct", uncommitted: [], unpushed: 1}}} =
               Tasks.complete_task(task, %{outcome: "done"})

      assert {:error, message} = Tools.call(task, "complete_task", %{"outcome" => "done"})
      assert message =~ "1 commit on main that the remote does not have"
      assert message =~ "git push origin main"
      assert message =~ "git pull --rebase origin main"
      assert message =~ "do not make a branch or a pull request"
      refute message =~ "git push -u"
      assert Sessions.get_session(task.id).status == "running"
    end

    test "a push the remote rejects is mended by a rebase and a second push",
         %{coordinator: coordinator} = context do
      {task, workspace} = direct_task(coordinator)
      commit(workspace.path, "entry.txt")
      push_from_elsewhere(context, "elsewhere.txt")

      # The remote has moved, so it turns the push away.
      assert {output, status} = git(workspace.path, ["push", "origin", "main"])
      assert status != 0
      assert output =~ "rejected"

      assert {:error, {:work_not_saved, %{unpushed: 1}}} =
               Tasks.complete_task(task, %{outcome: "done"})

      # What the worker is told to do.
      git!(workspace.path, ["pull", "--quiet", "--rebase", "origin", "main"])
      git!(workspace.path, ["push", "--quiet", "origin", "main"])

      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
      assert "entry.txt" in remote_files(context)
      assert "elsewhere.txt" in remote_files(context)
    end

    test "a task that changed nothing completes", %{coordinator: coordinator} do
      {task, _workspace} = direct_task(coordinator)
      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "read"})
    end

    test "the worker can say why the work cannot be pushed", %{coordinator: coordinator} do
      {task, workspace} = direct_task(coordinator)
      commit(workspace.path, "entry.txt")

      assert {:ok, %Session{status: "completed"}} =
               Tasks.complete_task(task, %{outcome: "done", unpushed_reason: "no network"})

      assert [%{"work_at_risk" => [_ | _]}] = reports(coordinator, "task_completed")
    end

    test "repo_finish: none refuses nothing on this lane either", %{coordinator: coordinator} do
      policy("workspaces:\n  repo_finish: none")
      {task, workspace} = direct_task(coordinator)
      commit(workspace.path, "entry.txt")

      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
      assert [%{"work_at_risk" => [_ | _]}] = reports(coordinator, "task_completed")
    end
  end

  describe "the listed checkout holds the task branches too" do
    test "a commit on the default branch that is not pushed stops completion, though a task branch has it",
         %{coordinator: coordinator, source: source} do
      {task, _workspace} = direct_task(coordinator)
      commit(source, "entry.txt")
      # A local branch that contains the same commit, as a task branch
      # cut from here could.
      git!(source, ["branch", "side", "main"])

      assert {:error, {:work_not_saved, %{lane: "direct", unpushed: 1, uncommitted: []}}} =
               Tasks.complete_task(task, %{outcome: "done"})

      assert Sessions.get_session(task.id).status == "running"
    end

    test "a task branch pushed elsewhere does not count against the default branch",
         %{coordinator: coordinator, source: source} do
      {:ok, %{task: branch_task}} = start(coordinator, %{}, "side-work")
      side = Workspaces.get(branch_task.workspace_id)
      commit(side.path, "side.txt")

      {task, _workspace} = direct_task(coordinator)
      assert task.status == "running"
      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "read"})
      assert git!(source, ["status", "--porcelain"]) == ""
    end

    test "the server no longer moves anything after a push", %{coordinator: coordinator} do
      {task, workspace} = direct_task(coordinator)
      commit(workspace.path, "entry.txt")
      git!(workspace.path, ["push", "--quiet", "origin", "main"])

      assert {:ok, %Session{status: "completed"}} =
               Tasks.complete_task(task, %{outcome: "logged"})

      assert events(task, "checkout_caught_up") == []
    end
  end

  describe "a direct-lane row from before, at Joseph's old clone" do
    # A row as the old code made it, pointing at a clone of the remote in
    # `<workspaces>/app/direct`, used by one finished task.
    defp old_row(%{remote: remote, coordinator: coordinator}) do
      old = Path.join([Paths.get(:workspaces), "app", "direct"])
      File.mkdir_p!(Path.dirname(old))
      git!(Path.dirname(old), ["clone", "--quiet", remote, old])
      identify(old)

      workspace =
        Joseph.Repo.insert!(%Workspace{
          type: "repo",
          repo: "app",
          lane: "direct",
          branch: "main",
          path: old
        })

      earlier =
        create_session(%{name: "earlier", workspace_id: workspace.id, parent_id: coordinator.id})

      {:ok, _} = Sessions.set_status(earlier.id, "starting")
      {:ok, _} = Sessions.set_status(earlier.id, "running")
      {:ok, earlier} = Sessions.set_status(earlier.id, "completed")

      {workspace, old, earlier}
    end

    test "is pointed at the listed checkout when the clone is as a task leaves it",
         %{coordinator: coordinator, source: source} = context do
      {workspace, old, earlier} = old_row(context)

      {task, again} = direct_task(coordinator)
      assert task.status == "running"
      assert again.id == workspace.id
      assert again.path == source
      assert Harness.context(task).cwd == source

      # The old clone is left for a person to delete.
      assert File.dir?(Path.join(old, ".git"))
      assert [%{"from" => ^old, "to" => ^source}] = events(earlier, "workspace_moved")
    end

    test "is pointed at the listed checkout when the clone has gone",
         %{coordinator: coordinator, source: source} = context do
      {workspace, old, _earlier} = old_row(context)
      File.rm_rf!(old)

      {task, again} = direct_task(coordinator)
      assert task.status == "running"
      assert again.id == workspace.id
      assert again.path == source
    end

    test "stays when the clone holds files that are not committed",
         %{coordinator: coordinator} = context do
      {workspace, old, _earlier} = old_row(context)
      File.write!(Path.join(old, "half.txt"), "half\n")

      {task, _workspace} = direct_task(coordinator)
      assert task.status == "failed"
      assert [%{"reason" => reason}] = events(task, "workspace_not_ready")
      assert reason =~ old
      assert reason =~ "half.txt"
      assert Workspaces.get(workspace.id).path == old
      assert File.read!(Path.join(old, "half.txt")) == "half\n"
    end

    test "stays when the clone holds commits the remote lacks",
         %{coordinator: coordinator} = context do
      {workspace, old, _earlier} = old_row(context)
      commit(old, "unpushed.txt")

      {task, _workspace} = direct_task(coordinator)
      assert task.status == "failed"
      assert [%{"reason" => reason}] = events(task, "workspace_not_ready")
      assert reason =~ "1 commit on main that the remote does not have"
      assert reason =~ old
      assert Workspaces.get(workspace.id).path == old
    end

    test "stays when the clone is on another branch", %{coordinator: coordinator} = context do
      {workspace, old, _earlier} = old_row(context)
      git!(old, ["checkout", "--quiet", "-b", "side"])

      {task, _workspace} = direct_task(coordinator)
      assert task.status == "failed"
      assert Workspaces.get(workspace.id).path == old
    end
  end

  describe "the branch lane" do
    test "cuts a new branch from the remote's default branch as it is now",
         %{coordinator: coordinator, source: source} = context do
      push_from_elsewhere(context, "elsewhere.txt")
      stale = git!(source, ["rev-parse", "main"])

      {:ok, %{task: task}} = start(coordinator)
      workspace = Workspaces.get(task.workspace_id)

      assert File.exists?(Path.join(workspace.path, "elsewhere.txt"))

      assert git!(workspace.path, ["rev-parse", "HEAD"]) ==
               git!(source, ["rev-parse", "origin/main"])

      # The listed checkout's own branch is not moved, and the new branch
      # does not track the default branch.
      assert git!(source, ["rev-parse", "main"]) == stale
      assert {_, status} = git(workspace.path, ["rev-parse", "task-one@{upstream}"])
      assert status != 0
    end

    test "falls back to what was last seen when the remote cannot be reached",
         %{coordinator: coordinator, source: source} = context do
      File.rename!(context.remote, context.remote <> ".gone")

      assert {:ok, %{task: task, decision: "started"}} = start(coordinator)
      workspace = Workspaces.get(task.workspace_id)

      assert git!(workspace.path, ["rev-parse", "HEAD"]) ==
               git!(source, ["rev-parse", "origin/main"])
    end

    test "still ends with a pushed branch, and its worktree goes at archive",
         %{coordinator: coordinator} = context do
      {:ok, %{task: task}} = start(coordinator)
      workspace = Workspaces.get(task.workspace_id)
      commit(workspace.path, "feature.txt")

      assert {:error, {:work_not_saved, %{lane: "branch", branch: "task-one", unpushed: 1}}} =
               Tasks.complete_task(task, %{outcome: "done"})

      git!(workspace.path, ["push", "--quiet", "-u", "origin", "task-one"])
      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
      refute "feature.txt" in remote_files(context)
      assert events(task, "checkout_caught_up") == []

      {:ok, _} = Tasks.archive_task(coordinator, task.id)
      refute File.dir?(workspace.path)
    end

    test "a kept worktree with the default branch checked out is not taken as that branch's",
         %{coordinator: coordinator} do
      {:ok, %{task: first}} = start(coordinator, %{branch: "feature"}, "first")
      workspace = Workspaces.get(first.workspace_id)
      git!(workspace.path, ["switch", "--quiet", "--ignore-other-worktrees", "main"])
      {:ok, _} = Tasks.complete_task(first, %{outcome: "done", unpushed_reason: "a test"})

      # Its row keeps the branch it was made for, and the default branch
      # stays the direct lane's.
      assert {:error, {:worktree_default, _path, "feature", "main"}} =
               start(coordinator, %{branch: "feature"}, "second")

      assert %Workspace{branch: "feature"} = Workspaces.get(workspace.id)
      assert {:error, {:default_branch, "app", "main"}} = start(coordinator, %{branch: "main"})

      assert Workspaces.explain({:worktree_default, workspace.path, "feature", "main"}) =~
               "default"
    end

    test "a clone of another branch alone still keeps the default branch off a task",
         %{coordinator: coordinator, base: base, remote: remote, source: source} do
      # The listed checkout is a clone of dev alone, whose fetch never
      # brings main, the remote's default branch.
      git!(source, ["push", "--quiet", "origin", "main:dev"])
      single = Path.join(base, "single")
      git!(base, ["clone", "--quiet", "--single-branch", "--branch", "dev", remote, single])
      Application.put_env(:joseph, :repos, %{"app" => single})
      refute git!(single, ["branch", "--all", "--list", "*main"]) =~ "main"

      assert {:error, {:default_branch, "app", "main"}} = start(coordinator, %{branch: "main"})
      assert tasks() == []
      refute git!(single, ["branch", "--list", "main"]) =~ "main"
    end
  end

  describe "instructions" do
    test "a worker on the direct lane is told to push to the default branch",
         %{coordinator: coordinator} do
      {task, _workspace} = direct_task(coordinator)
      instructions = Harness.context(task).instructions

      assert instructions =~ "on its default branch main"
      assert instructions =~ "Commit all of your work on main"
      assert instructions =~ "git push origin main"
      assert instructions =~ "git pull --rebase origin main"
      assert instructions =~ "git pull --ff-only origin main"
      assert instructions =~ "do not open a pull request"
      assert instructions =~ "Do not force a push"

      refute instructions =~ "gh pr create"
      refute instructions =~ "git push -u origin"
      refute instructions =~ "do not push to it"
    end

    test "a worker on a branch is told to push the branch and open a pull request",
         %{coordinator: coordinator} do
      {:ok, %{task: task}} = start(coordinator)
      instructions = Harness.context(task).instructions

      assert instructions =~ "Commit all of your work on task-one"
      assert instructions =~ "git push -u origin task-one"
      assert instructions =~ "gh pr create"
      assert instructions =~ "Do not merge into the default branch and do not push to it"

      refute instructions =~ "git push origin main"
      refute instructions =~ "do not open a pull request"
    end

    test "repo_finish: none gives a worker on the direct lane no rule",
         %{coordinator: coordinator} do
      {task, _workspace} = direct_task(coordinator)
      policy("workspaces:\n  repo_finish: none")
      refute Harness.context(task).instructions =~ "git push"
    end

    test "Joseph is told the modes, how to choose a lane, and what each repository has" do
      instructions = Joseph.Coordinator.instructions()

      assert instructions =~ "Each repository has a git mode"
      assert instructions =~ "- branch: the branch lane only"
      assert instructions =~ "- direct: the direct lane only"
      assert instructions =~ "- mixed: both"
      assert instructions =~ "When you leave it out the task gets the branch lane"
      assert instructions =~ "The repositories and their modes: app (mixed)."
      assert instructions =~ "list_repos"
      assert instructions =~ "open no pull request"
      assert instructions =~ "not as a finished task leaves it"

      repos("direct")

      assert Joseph.Coordinator.instructions() =~
               "The repositories and their modes: app (direct)."

      Application.put_env(:joseph, :repos, %{})
      assert Joseph.Coordinator.instructions() =~ "No repository is configured"
    end

    test "start_task describes the lane" do
      coordinator = Sessions.coordinator()
      [start_task] = for %{name: "start_task"} = tool <- Tools.list(coordinator), do: tool
      lane = start_task.inputSchema.properties.workspace.properties.lane

      assert lane.enum == ["branch", "direct"]
      assert lane.description =~ "a task gets branch when you leave this out"
    end
  end
end
