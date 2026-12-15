defmodule Joseph.WorkspacesTest do
  # Works on a real git repository in the temporary directory.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness
  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.Sessions
  alias Joseph.Sessions.Session
  alias Joseph.Tasks
  alias Joseph.Workspaces
  alias Joseph.Workspaces.Workspace

  setup do
    stop_sessions_on_exit()

    source =
      Path.join(System.tmp_dir!(), "joseph-test/source-#{System.unique_integer([:positive])}")

    File.mkdir_p!(source)
    git!(source, ["init", "--quiet", "--initial-branch", "main"])
    File.write!(Path.join(source, "README.md"), "hello\n")
    git!(source, ["add", "README.md"])

    git!(source, [
      "-c",
      "user.name=Test",
      "-c",
      "user.email=test@example.com",
      "commit",
      "--quiet",
      "-m",
      "first"
    ])

    Application.put_env(:joseph, :repos, %{"app" => source})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(source)
      File.rm_rf!(Path.join(Paths.get(:workspaces), "app"))
    end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    %{source: source, coordinator: coordinator}
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp types(session), do: session.id |> Sessions.list_events() |> Enum.map(& &1.type)

  defp last_event(session, type) do
    session.id |> Sessions.list_events() |> Enum.filter(&(&1.type == type)) |> List.last()
  end

  # The summary gives a reason for leaving work in the worktree, so that a
  # test can finish a task whose work is not committed.
  defp finish_and_archive(coordinator, task) do
    {:ok, _} = Tasks.complete_task(task, %{outcome: "done", unpushed_reason: "a test"})
    {:ok, _} = Tasks.archive_task(coordinator, task.id)
  end

  describe "scratch workspaces" do
    test "a task works in a scratch area by default", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})

      assert %Workspace{type: "scratch", path: path, ttl: ttl} = Workspaces.get(task.workspace_id)
      assert ttl == 7 * 24 * 60 * 60
      assert Path.dirname(path) == Paths.get(:scratch)
      assert File.dir?(path)

      assert %{cwd: ^path, trust_dir: trust_dir} = Harness.context(task)
      assert trust_dir == Paths.get(:scratch)
    end

    test "archiving the task removes the area and the harness files",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      File.write!(Path.join(workspace.path, "notes.txt"), "x")
      runtime = Paths.session_dir(:runtime, task.id)

      finish_and_archive(coordinator, task)

      refute File.exists?(workspace.path)
      refute File.exists?(runtime)
      assert Workspaces.get(workspace.id).removed_at
      assert Enum.take(types(task), -2) == ["workspace_removed", "files_removed"]
      assert last_event(task, "workspace_removed").payload["path"] == workspace.path
    end

    test "unarchiving the task does not bring the area back", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)

      finish_and_archive(coordinator, task)
      {:ok, %Session{status: "completed"}} = Tasks.unarchive_task(coordinator, task.id)

      refute File.exists?(workspace.path)
      assert {:error, :workspace_removed} = Tasks.promote_workspace(coordinator, task.id, "kept")
    end

    test "sweep removes an area once its sessions have been finished for its ttl",
         %{coordinator: coordinator} do
      {:ok, done} = Tasks.start_task(coordinator, %{brief: "a"})
      {:ok, busy} = Tasks.start_task(coordinator, %{brief: "b"})
      {:ok, _} = Tasks.complete_task(done, %{outcome: "done"})

      assert Workspaces.sweep() == []

      later = DateTime.add(DateTime.utc_now(), 8, :day)
      assert [%Workspace{id: id}] = Workspaces.sweep(later)
      assert id == done.workspace_id

      refute File.exists?(Workspaces.get(done.workspace_id).path)
      assert File.dir?(Workspaces.get(busy.workspace_id).path)

      assert last_event(done, "workspace_removed").payload["reason"] == "scratch_ttl"
      assert Workspaces.sweep(later) == []
    end
  end

  describe "repo workspaces" do
    test "a task gets a worktree on its own branch", %{source: source, coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{
          brief: "a",
          workspace: %{type: "repo", repo: "app", branch: "WEB-12-fix-login"}
        })

      assert %Workspace{type: "repo", repo: "app", branch: "WEB-12-fix-login", path: path} =
               Workspaces.get(task.workspace_id)

      assert String.starts_with?(
               path,
               Path.join(Paths.get(:workspaces), "app/worktrees/WEB-12-fix-login-")
             )

      assert Workspaces.worktrees_dir("app") == Path.join(Paths.get(:workspaces), "app/worktrees")
      assert File.read!(Path.join(path, "README.md")) == "hello\n"
      assert git!(path, ["branch", "--show-current"]) == "WEB-12-fix-login"
      assert git!(source, ["branch", "--show-current"]) == "main"

      # Claude Code asks about the repository a worktree belongs to.
      assert %{cwd: ^path, trust_dir: ^source} = Harness.context(task)
    end

    test "the branch is named after the task when none is given", %{coordinator: coordinator} do
      spec = %{type: "repo", repo: "app"}

      {:ok, named} =
        Tasks.start_task(coordinator, %{brief: "a", name: "Fix the login!", workspace: spec})

      assert Workspaces.get(named.workspace_id).branch == "Fix-the-login"

      {:ok, unnamed} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      assert "joseph-" <> _ = Workspaces.get(unnamed.workspace_id).branch
    end

    test "a branch that exists is checked out", %{source: source} do
      git!(source, ["branch", "old-work"])

      assert {:ok, workspace} =
               Workspaces.create(%{type: "repo", repo: "app", branch: "old-work"})

      assert git!(workspace.path, ["branch", "--show-current"]) == "old-work"
    end

    test "a later task joins the worktree, which lasts until both are archived",
         %{source: source, coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "one"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      {:ok, _} = Tasks.complete_task(first, %{outcome: "done"})

      {:ok, second} = Tasks.start_task(coordinator, %{brief: "b", workspace: spec})
      assert second.workspace_id == first.workspace_id
      path = Workspaces.get(first.workspace_id).path

      {:ok, _} = Tasks.archive_task(coordinator, first.id)
      assert File.dir?(path)
      assert last_event(first, "workspace_kept").payload["reason"] == "in_use"

      finish_and_archive(coordinator, second)
      refute File.exists?(path)
      assert Enum.take(types(second), -2) == ["workspace_removed", "files_removed"]
      assert git!(source, ["branch", "--list", "one"]) =~ "one"

      # The branch can be worked on again, in a new worktree.
      {:ok, third} = Tasks.start_task(coordinator, %{brief: "c", workspace: spec})
      assert third.workspace_id != first.workspace_id
    end

    test "a worktree with work that is not committed is kept", %{coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "repo", repo: "app"}})

      workspace = Workspaces.get(task.workspace_id)
      File.write!(Path.join(workspace.path, "README.md"), "changed\n")

      finish_and_archive(coordinator, task)

      assert %Session{status: "archived"} = Sessions.get_session(task.id)
      assert File.read!(Path.join(workspace.path, "README.md")) == "changed\n"
      assert Workspaces.get(workspace.id).removed_at == nil
      assert last_event(task, "workspace_kept").payload["reason"] =~ "modified or untracked"
    end

    test "a kept worktree is removed by a later sweep once its work is committed",
         %{coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "repo", repo: "app"}})

      workspace = Workspaces.get(task.workspace_id)
      File.write!(Path.join(workspace.path, "README.md"), "changed\n")
      finish_and_archive(coordinator, task)

      assert Workspaces.sweep() == []
      assert File.dir?(workspace.path)

      git!(workspace.path, [
        "-c",
        "user.name=Test",
        "-c",
        "user.email=test@example.com",
        "commit",
        "--quiet",
        "-am",
        "second"
      ])

      assert [%Workspace{id: id}] = Workspaces.sweep()
      assert id == workspace.id
      refute File.exists?(workspace.path)
      assert last_event(task, "workspace_removed").payload["reason"] == "retried"
    end

    test "a worktree in the old flat layout keeps working from the path its row stores",
         %{source: source, coordinator: coordinator} do
      # As the old code made it: `<workspaces>/app/<branch>-<id>`.
      flat = Path.join([Paths.get(:workspaces), "app", "flat-work-0123abcd"])
      git!(source, ["worktree", "add", "--quiet", "-b", "flat-work", flat])

      workspace =
        Joseph.Repo.insert!(%Workspace{
          type: "repo",
          repo: "app",
          branch: "flat-work",
          path: flat
        })

      spec = %{type: "repo", repo: "app", branch: "flat-work"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      assert first.workspace_id == workspace.id
      assert Harness.context(first).cwd == flat

      # Kept at archive while it has work that is not committed, then swept.
      File.write!(Path.join(flat, "README.md"), "changed\n")
      finish_and_archive(coordinator, first)
      assert File.dir?(flat)
      assert Workspaces.sweep() == []

      git!(flat, ["checkout", "--quiet", "README.md"])
      assert [%Workspace{id: id}] = Workspaces.sweep()
      assert id == workspace.id
      refute File.exists?(flat)
      refute File.exists?(Workspaces.worktrees_dir("app"))
    end

    test "bad requests create nothing", %{coordinator: coordinator} do
      start = fn spec -> Tasks.start_task(coordinator, %{brief: "a", workspace: spec}) end

      assert {:error, {:unknown_repo, "other"}} = start.(%{type: "repo", repo: "other"})
      assert {:error, :repo_required} = start.(%{type: "repo"})
      assert {:error, :name_required} = start.(%{type: "named"})
      assert {:error, {:unsupported_workspace_type, "cloud"}} = start.(%{type: "cloud"})
      assert {:error, :invalid_workspace} = start.("somewhere")

      assert {:error, {:invalid_branch, "a..b"}} =
               start.(%{type: "repo", repo: "app", branch: "a..b"})

      assert {:error, {:invalid_branch, "-rf"}} =
               start.(%{type: "repo", repo: "app", branch: "-rf"})

      assert Tasks.list_tasks() == []
      assert Workspaces.list() == []
    end
  end

  describe "through MCP" do
    test "start_task takes a workspace and returns it", %{coordinator: coordinator} do
      assert {:ok, %{task: task}} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "a",
                 "workspace" => %{"type" => "repo", "repo" => "app", "branch" => "two"}
               })

      assert %{type: "repo", repo: "app", branch: "two", lane: "branch"} = task.workspace
      refute Map.has_key?(task.workspace, :path)

      assert {:ok, %{task: %{workspace: %{path: path, removed_at: nil}}}} =
               Tools.call(coordinator, "get_task", %{"task_id" => task.id})

      assert File.dir?(path)

      assert {:ok, %{task: %{id: id}, decision: "joined", rule: "delegation.when_busy=queue"}} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "b",
                 "workspace" => %{"type" => "repo", "repo" => "app", "branch" => "two"}
               })

      assert id == task.id

      assert {:error, "no repository called nope is configured"} =
               Tools.call(coordinator, "start_task", %{
                 "brief" => "b",
                 "workspace" => %{"type" => "repo", "repo" => "nope"}
               })
    end
  end
end
