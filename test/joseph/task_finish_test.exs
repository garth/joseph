defmodule Joseph.TaskFinishTest do
  # How a task in a repository ends: the check on its worktree, and its
  # pull request. Works on real git repositories in the temporary directory.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness
  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.Policy
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Session}
  alias Joseph.Tasks
  alias Joseph.Workspaces

  @pr "https://github.com/example/app/pull/12"

  setup do
    stop_sessions_on_exit()

    base =
      Path.join(System.tmp_dir!(), "joseph-test/finish-#{System.unique_integer([:positive])}")

    source = Path.join(base, "source")
    remote = Path.join(base, "remote.git")

    File.mkdir_p!(source)
    git!(source, ["init", "--quiet", "--initial-branch", "main"])
    git!(source, ["config", "user.name", "Test"])
    git!(source, ["config", "user.email", "test@example.com"])
    File.write!(Path.join(source, "README.md"), "hello\n")
    git!(source, ["add", "README.md"])
    git!(source, ["commit", "--quiet", "-m", "first"])

    Application.put_env(:joseph, :repos, %{"app" => source})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(base)
      File.rm_rf!(Path.join(Paths.get(:workspaces), "app"))
      File.rm_rf!(Paths.get(:config))
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    %{base: base, source: source, remote: remote, coordinator: coordinator}
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(output)
  end

  # Gives the repository a remote called origin that has its main branch.
  defp add_remote(%{source: source, remote: remote}) do
    git!(source, ["init", "--quiet", "--bare", "--initial-branch", "main", remote])
    git!(source, ["remote", "add", "origin", remote])
    git!(source, ["push", "--quiet", "origin", "main"])
    # For `gh`, which is told the repository's name. Nothing talks to it.
    git!(source, ["remote", "add", "github", "https://github.com/example/app.git"])
  end

  defp repo_task(coordinator, branch \\ "task-one") do
    {:ok, task} =
      Tasks.start_task(coordinator, %{
        brief: "a",
        name: branch,
        workspace: %{type: "repo", repo: "app", branch: branch}
      })

    {task, Workspaces.get(task.workspace_id)}
  end

  defp commit(workspace, file \\ "new.txt") do
    File.write!(Path.join(workspace.path, file), "work\n")
    git!(workspace.path, ["add", file])
    git!(workspace.path, ["commit", "--quiet", "-m", "work"])
  end

  defp push(workspace), do: git!(workspace.path, ["push", "--quiet", "-u", "origin", "HEAD"])

  defp policy(front_matter) do
    File.mkdir_p!(Paths.get(:config))
    File.write!(Policy.path(), "---\n#{front_matter}\n---\n")
  end

  defp report(coordinator) do
    coordinator.id
    |> Sessions.list_inputs()
    |> Enum.map(&Jason.decode!(&1.body))
    |> Enum.filter(&(&1["type"] == "task_completed"))
    |> List.last()
    |> Map.fetch!("payload")
  end

  defp types(session), do: session.id |> Sessions.list_events() |> Enum.map(& &1.type)

  defp status(task), do: Sessions.get_session(task.id).status

  describe "the check on the worktree" do
    test "work that is committed and pushed completes", %{coordinator: coordinator} = context do
      add_remote(context)
      {task, workspace} = repo_task(coordinator)
      commit(workspace)
      push(workspace)

      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
      payload = report(coordinator)
      refute Map.has_key?(payload, "work_at_risk")
      assert payload["pr_url"] == nil
      refute "completion_refused" in types(task)
    end

    test "a task that changed nothing completes, even when its base is ahead of the remote",
         %{coordinator: coordinator, source: source} = context do
      add_remote(context)
      File.write!(Path.join(source, "local.txt"), "not pushed\n")
      git!(source, ["add", "local.txt"])
      git!(source, ["commit", "--quiet", "-m", "local only"])

      {task, _workspace} = repo_task(coordinator)

      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "read"})
      refute Map.has_key?(report(coordinator), "work_at_risk")
    end

    test "changes that are not committed stop it", %{coordinator: coordinator} = context do
      add_remote(context)
      {task, workspace} = repo_task(coordinator)
      File.write!(Path.join(workspace.path, "README.md"), "changed\n")
      File.write!(Path.join(workspace.path, "untracked.txt"), "new\n")

      assert {:error, {:work_not_saved, details}} =
               Tasks.complete_task(task, %{outcome: "done"})

      assert Enum.sort(details.uncommitted) == ["README.md", "untracked.txt"]
      assert details.unpushed == 0
      assert details.branch == "task-one"
      assert status(task) == "running"
      assert "completion_refused" in types(task)
      refute "task_completed" in types(task)

      # Once the work is committed and pushed, the same call goes through.
      git!(workspace.path, ["add", "-A"])
      git!(workspace.path, ["commit", "--quiet", "-m", "work"])
      push(workspace)
      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
    end

    test "commits that are not pushed stop it", %{coordinator: coordinator} = context do
      add_remote(context)
      {task, workspace} = repo_task(coordinator)
      commit(workspace)

      assert {:error, {:work_not_saved, %{uncommitted: [], unpushed: 1, remote?: true}}} =
               Tasks.complete_task(task, %{outcome: "done"})

      assert status(task) == "running"

      push(workspace)
      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
    end

    test "a message the task has not read stops it after the worktree is in order",
         %{coordinator: coordinator} = context do
      add_remote(context)
      {task, workspace} = repo_task(coordinator)
      commit(workspace)
      {:ok, %Input{state: "queued"}} = Tasks.send_to_task(coordinator, task.id, "one more thing")

      # The worktree is checked first, and the message stays unread.
      assert {:error, {:work_not_saved, %{unpushed: 1}}} =
               Tasks.complete_task(task, %{outcome: "done"})

      assert [_brief, %Input{body: "one more thing", state: "queued"}] =
               Sessions.list_inputs(task.id)

      # With the work pushed, the session server refuses for the message.
      push(workspace)

      assert {:error, {:unread_input, [%Input{body: "one more thing"}]}} =
               task |> Tasks.complete_task(%{outcome: "done"}) |> shown(task)

      assert status(task) == "running"
      refute "task_completed" in types(task)

      reasons =
        for %{type: "completion_refused", payload: payload} <- Sessions.list_events(task.id),
            do: payload["reason"] || payload[:reason]

      assert reasons == ["work_not_saved", "unread_input"]

      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
    end

    test "the worker is told what to commit and push", %{coordinator: coordinator} = context do
      add_remote(context)
      {task, workspace} = repo_task(coordinator)
      commit(workspace)
      File.write!(Path.join(workspace.path, "README.md"), "changed\n")

      assert {:error, message} = Tools.call(task, "complete_task", %{"outcome" => "done"})
      assert message =~ "The task is not completed"
      assert message =~ "1 file with changes that are not committed: README.md"
      assert message =~ "1 commit on the branch task-one that is on no remote"
      assert message =~ "git push -u origin task-one"
      assert message =~ "pull request"
      assert message =~ "unpushed_reason"
    end

    test "a worker that cannot push says why, and the report carries the problem",
         %{coordinator: coordinator} = context do
      add_remote(context)
      {task, workspace} = repo_task(coordinator)
      commit(workspace)
      File.write!(Path.join(workspace.path, "README.md"), "changed\n")

      assert {:ok, %{task: %{status: "completed"}}} =
               Tools.call(task, "complete_task", %{
                 "outcome" => "done",
                 "needs_attention" => ["look at the tests"],
                 "unpushed_reason" => "the remote refuses the push"
               })

      payload = report(coordinator)

      assert [files, commits, reason] = payload["work_at_risk"]
      assert files =~ "1 file in #{workspace.path} has changes that are not committed"
      assert files =~ "README.md"
      assert commits =~ "1 commit on the branch task-one has not been pushed"
      assert reason =~ "the remote refuses the push"
      assert payload["needs_attention"] == [files, commits, reason, "look at the tests"]
    end

    test "with no remote, committed work completes and is flagged",
         %{coordinator: coordinator} do
      {task, workspace} = repo_task(coordinator)
      commit(workspace)

      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
      assert [note] = report(coordinator)["work_at_risk"]
      assert note =~ "the repository has no remote"
    end

    test "with no remote, a task that changed nothing completes without a flag",
         %{coordinator: coordinator} do
      {task, _workspace} = repo_task(coordinator)

      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
      refute Map.has_key?(report(coordinator), "work_at_risk")
    end

    test "with no remote, changes that are not committed still stop it",
         %{coordinator: coordinator} do
      {task, workspace} = repo_task(coordinator)
      File.write!(Path.join(workspace.path, "README.md"), "changed\n")

      assert {:error, message} = Tools.call(task, "complete_task", %{"outcome" => "done"})
      assert message =~ "README.md"
      assert message =~ "no remote"
      refute message =~ "git push"
      assert status(task) == "running"
    end

    test "a task in a scratch area is not checked", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      File.write!(Path.join(workspace.path, "notes.txt"), "notes\n")

      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
      refute Map.has_key?(report(coordinator), "work_at_risk")
    end

    test "with repo_finish none nothing is refused, and the report still says what is left",
         %{coordinator: coordinator} = context do
      add_remote(context)
      policy("workspaces:\n  repo_finish: none")
      {task, workspace} = repo_task(coordinator)
      commit(workspace)

      assert {:ok, %Session{status: "completed"}} = Tasks.complete_task(task, %{outcome: "done"})
      assert [note] = report(coordinator)["work_at_risk"]
      assert note =~ "has not been pushed"
    end

    test "a policy that cannot be read does not switch the check off",
         %{coordinator: coordinator} = context do
      add_remote(context)
      {task, workspace} = repo_task(coordinator)
      commit(workspace)
      policy("workspaces:\n  repo_finish: whenever")

      assert {:error, {:work_not_saved, _}} = Tasks.complete_task(task, %{outcome: "done"})
    end
  end

  describe "the pull request" do
    test "the address the worker gives is recorded, reported and listed",
         %{coordinator: coordinator} = context do
      add_remote(context)
      {task, workspace} = repo_task(coordinator)
      commit(workspace)
      push(workspace)

      assert {:ok, %{task: %{pr_url: @pr}}} =
               Tools.call(task, "complete_task", %{"outcome" => "done", "pr_url" => @pr})

      assert Sessions.get_session(task.id).pr_url == @pr
      assert report(coordinator)["pr_url"] == @pr
      assert "pr_recorded" in types(task)

      assert {:ok, %{tasks: [%{pr_url: @pr}]}} = Tools.call(coordinator, "list_tasks", %{})

      assert {:ok, %{task: %{pr_url: @pr}}} =
               Tools.call(coordinator, "get_task", %{"task_id" => task.id})
    end

    test "a task without one has none", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      assert {:ok, %{tasks: [%{pr_url: nil}]}} = Tools.call(coordinator, "list_tasks", %{})
      assert {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
      assert report(coordinator)["pr_url"] == nil
      assert Sessions.get_session(task.id).pr_url == nil
    end

    test "an address that is not a web address is refused", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})

      assert {:error, message} =
               Tools.call(task, "complete_task", %{
                 "outcome" => "done",
                 "pr_url" => "javascript:alert(1)"
               })

      assert message =~ "pr_url must be"
      assert status(task) == "running"
    end

    test "without an address, gh is asked about a branch that has been pushed",
         %{coordinator: coordinator, base: base} = context do
      add_remote(context)
      gh = Path.join(base, "gh")

      File.write!(gh, """
      #!/bin/sh
      echo "$PWD: $@" > "#{base}/gh-args"
      echo "#{@pr}"
      """)

      File.chmod!(gh, 0o755)
      Application.put_env(:joseph, :gh, gh)
      on_exit(fn -> Application.put_env(:joseph, :gh, false) end)

      # A branch that was never pushed cannot have a pull request.
      {quiet, _workspace} = repo_task(coordinator, "task-quiet")
      assert {:ok, _} = Tasks.complete_task(quiet, %{outcome: "read"})
      assert Sessions.get_session(quiet.id).pr_url == nil
      refute File.exists?(Path.join(base, "gh-args"))

      {task, workspace} = repo_task(coordinator)
      commit(workspace)
      push(workspace)

      assert {:ok, %Session{pr_url: @pr}} = Tasks.complete_task(task, %{outcome: "done"})
      assert report(coordinator)["pr_url"] == @pr

      # Away from the worktree, where it would run git, with the repository named.
      assert File.read!(Path.join(base, "gh-args")) =~
               "/: pr view task-one --repo example/app --json url"
    end

    # Review of PR #276, defect 2: such a pull request is still open, and
    # nothing but its row in the Needs you list would say so.
    test "a task that fails or is cancelled has its pull request recorded as well",
         %{coordinator: coordinator, base: base} = context do
      add_remote(context)
      gh = Path.join(base, "gh")
      File.write!(gh, "#!/bin/sh\necho \"#{@pr}/files\"\n")
      File.chmod!(gh, 0o755)
      Application.put_env(:joseph, :gh, gh)
      on_exit(fn -> Application.put_env(:joseph, :gh, false) end)

      {failed, workspace} = repo_task(coordinator, "task-failed")
      commit(workspace)
      push(workspace)
      assert {:ok, %Session{status: "failed"}} = Tasks.fail_task(failed, "The import broke.")

      {cancelled, workspace} = repo_task(coordinator, "task-cancelled")
      commit(workspace)
      push(workspace)
      assert {:ok, _} = Tasks.cancel_task(coordinator, cancelled.id)

      # One that reported an address keeps it, and gh is not asked.
      {reported, workspace} = repo_task(coordinator, "task-reported")
      commit(workspace)
      push(workspace)
      other = "https://github.com/example/app/pull/13"
      {:ok, _} = Sessions.set_pr_url(reported.id, other)
      assert {:ok, _} = Tasks.cancel_task(coordinator, reported.id)

      for {task, status, url} <- [
            {failed, "failed", @pr <> "/files"},
            {cancelled, "cancelled", @pr <> "/files"},
            {reported, "cancelled", other}
          ] do
        assert %Session{status: ^status, pr_url: ^url} = Sessions.get_session(task.id)
      end

      # Each has a row for the list, with the address as far as its number.
      rows =
        Repo.all(
          from n in Joseph.Needs.Need,
            where: n.kind == "pull_request",
            select: {n.session_id, n.title}
        )

      assert Enum.sort(rows) ==
               Enum.sort([{failed.id, @pr}, {cancelled.id, @pr}, {reported.id, other}])
    end

    test "a gh that fails, or is not there, changes nothing",
         %{coordinator: coordinator, base: base} = context do
      add_remote(context)
      gh = Path.join(base, "gh")
      File.write!(gh, "#!/bin/sh\necho 'no pull requests found' >&2\nexit 1\n")
      File.chmod!(gh, 0o755)
      Application.put_env(:joseph, :gh, gh)
      on_exit(fn -> Application.put_env(:joseph, :gh, false) end)

      {task, workspace} = repo_task(coordinator)
      commit(workspace)
      push(workspace)

      assert {:ok, %Session{status: "completed", pr_url: nil}} =
               Tasks.complete_task(task, %{outcome: "done"})

      Application.put_env(:joseph, :gh, Path.join(base, "no-such-gh"))
      {other, workspace} = repo_task(coordinator, "task-two")
      commit(workspace)
      push(workspace)

      assert {:ok, %Session{status: "completed", pr_url: nil}} =
               Tasks.complete_task(other, %{outcome: "done"})
    end
  end

  describe "a gh that hangs" do
    test "is given up on at gh_timeout and changes nothing",
         %{coordinator: coordinator, base: base} = context do
      add_remote(context)
      gh = Path.join(base, "gh")
      File.write!(gh, "#!/bin/sh\nexec sleep 30\n")
      File.chmod!(gh, 0o755)
      Application.put_env(:joseph, :gh, gh)
      Application.put_env(:joseph, :gh_timeout, 500)

      on_exit(fn ->
        Application.put_env(:joseph, :gh, false)
        Application.delete_env(:joseph, :gh_timeout)
      end)

      {task, workspace} = repo_task(coordinator)
      commit(workspace)
      push(workspace)

      started = System.monotonic_time(:millisecond)

      assert {:ok, %Session{status: "completed", pr_url: nil}} =
               Tasks.complete_task(task, %{outcome: "done"})

      assert System.monotonic_time(:millisecond) - started < 15_000
    end
  end

  describe "the standing rule" do
    test "a worker in a repository is told how to finish", %{coordinator: coordinator} do
      {task, _workspace} = repo_task(coordinator)
      instructions = Harness.context(task).instructions

      assert instructions =~ "Commit all of your work on task-one"
      assert instructions =~ "git push -u origin task-one"
      assert instructions =~ "gh pr create"
      assert instructions =~ "pr_url"
      assert instructions =~ "Do not merge into the default branch"
    end

    test "a worker in a scratch area is not", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      refute Harness.context(task).instructions =~ "git push"
    end

    test "repo_finish push leaves out the pull request, and none leaves out the rule",
         %{coordinator: coordinator} do
      {task, _workspace} = repo_task(coordinator)

      policy("workspaces:\n  repo_finish: push")
      instructions = Harness.context(task).instructions
      assert instructions =~ "git push -u origin task-one"
      refute instructions =~ "gh pr create"
      assert Joseph.Coordinator.instructions() =~ "push the branch, and never to merge"

      policy("workspaces:\n  repo_finish: none")
      refute Harness.context(task).instructions =~ "git push"
      assert Joseph.Coordinator.instructions() =~ "No standing rule says how such a task ends"
    end

    test "Joseph is told the rule and to pass on the pull request" do
      instructions = Joseph.Coordinator.instructions()

      assert instructions =~ "open a pull request against the repository's default branch"
      assert instructions =~ "a brief must not ask for a merge"
      assert instructions =~ "put the link in your summary to the user"
      assert instructions =~ "work_at_risk"
    end
  end
end
