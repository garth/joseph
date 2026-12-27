defmodule Joseph.ArchiveGraceTest do
  # The grace period after an archive, on a real git repository in the
  # temporary directory.
  use Joseph.DataCase

  import Ecto.Query
  import ExUnit.CaptureLog
  import Joseph.SessionHelpers

  alias Joseph.Paths
  alias Joseph.Policy
  alias Joseph.Preferences
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{Cleanup, Session}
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
    commit!(source, "first")

    Application.put_env(:joseph, :repos, %{"app" => source})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      File.rm_rf!(source)
      File.rm_rf!(Path.join(Paths.get(:workspaces), "app"))
    end)

    {:ok, 7} = Preferences.put_archive_days(7)
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    %{source: source, coordinator: coordinator}
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp commit!(dir, message) do
    git!(dir, [
      "-c",
      "user.name=Test",
      "-c",
      "user.email=test@example.com",
      "commit",
      "--quiet",
      "-am",
      message
    ])
  end

  defp types(session), do: session.id |> Sessions.list_events() |> Enum.map(& &1.type)

  defp last_event(session, type) do
    session.id |> Sessions.list_events() |> Enum.filter(&(&1.type == type)) |> List.last()
  end

  defp finish_and_archive(coordinator, task) do
    {:ok, _} = Tasks.complete_task(task, %{outcome: "done", unpushed_reason: "a test"})
    {:ok, archived} = Tasks.archive_task(coordinator, task.id)
    archived
  end

  defp days_later(days), do: DateTime.add(DateTime.utc_now(), days * 86_400 + 60, :second)

  defp at_archive(session), do: Sessions.get_session(session.id).archived_at

  # Moves the session's archive back past its grace period, for a sweep
  # that runs at the time it is.
  defp over(session) do
    Repo.update_all(from(s in Session, where: s.id == ^session.id),
      set: [archived_at: DateTime.add(DateTime.utc_now(), -8 * 86_400, :second)]
    )
  end

  defp with_archive_config(config) do
    before = Application.get_env(:joseph, :archive)
    Application.put_env(:joseph, :archive, Keyword.merge(before, config))
    on_exit(fn -> Application.put_env(:joseph, :archive, before) end)
  end

  describe "the setting" do
    test "takes whole days from 0 to the maximum" do
      assert {:ok, 0} = Preferences.put_archive_days("0")
      assert Preferences.archive_days() == 0
      assert {:ok, 365} = Preferences.put_archive_days(" 365 ")
      assert Preferences.archive_days() == 365
      assert Preferences.max_archive_days() == 365

      for bad <- [366, -1, "-1", "1.5", "two", 2.0, "7 days"] do
        assert {:error, :invalid} = Preferences.put_archive_days(bad)
      end

      assert Preferences.archive_days() == 365

      # Nothing chosen is the configured default, which tests set to 0.
      assert {:ok, 0} = Preferences.put_archive_days("")
      assert Preferences.archive_days() == Preferences.default_archive_days()
    end

    test "a change applies to the next sweep", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      finish_and_archive(coordinator, task)

      assert Cleanup.sweep(days_later(3)) == []
      {:ok, 2} = Preferences.put_archive_days(2)
      assert Cleanup.sweep(days_later(3)) == [task.id]
    end
  end

  describe "a scratch area" do
    test "is kept for the grace period and then removed", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      runtime = Paths.session_dir(:runtime, task.id)

      archived = finish_and_archive(coordinator, task)

      # The agent's runtime files go at once; the area stays.
      refute File.exists?(runtime)
      assert File.dir?(workspace.path)
      assert %Session{cleaned_up_at: nil} = Sessions.get_session(task.id)
      assert Cleanup.removal_due(archived) == DateTime.add(archived.archived_at, 7 * 86_400)

      assert Cleanup.sweep() == []
      assert Cleanup.sweep(days_later(6)) == []
      assert Workspaces.sweep(days_later(8)) == []
      assert File.dir?(workspace.path)

      assert Cleanup.sweep(days_later(7)) == [task.id]
      refute File.exists?(workspace.path)
      assert %Session{cleaned_up_at: %DateTime{}} = session = Sessions.get_session(task.id)
      assert Cleanup.removal_due(session) == nil
      assert Enum.take(types(task), -2) == ["workspace_removed", "files_removed"]

      # Only once.
      assert Cleanup.sweep(days_later(8)) == []
    end

    test "unarchiving within the grace period gets everything back",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      File.write!(Path.join(workspace.path, "notes.txt"), "x")

      finish_and_archive(coordinator, task)
      {:ok, %Session{status: "completed"}} = Tasks.unarchive_task(coordinator, task.id)

      assert Cleanup.sweep(days_later(30)) == []
      assert File.read!(Path.join(workspace.path, "notes.txt")) == "x"
      refute "files_removed" in types(task)

      assert {:ok, %Workspace{type: "named"}} =
               Tasks.promote_workspace(
                 coordinator,
                 task.id,
                 "kept-#{System.unique_integer([:positive])}"
               )
    end

    test "unarchiving after the grace period brings back the task alone",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)

      finish_and_archive(coordinator, task)
      assert Cleanup.sweep(days_later(8)) == [task.id]
      {:ok, %Session{status: "completed"}} = Tasks.unarchive_task(coordinator, task.id)

      refute File.exists?(workspace.path)
      assert {:error, :workspace_removed} = Tasks.promote_workspace(coordinator, task.id, "kept")

      # Archived again, nothing is kept, and the card must not say it is.
      {:ok, again} = Tasks.archive_task(coordinator, task.id)
      assert %DateTime{} = again.cleaned_up_at
      assert Cleanup.removal_due(again) == nil
      assert Cleanup.sweep(days_later(8)) == []
    end

    test "archived again with its files still there starts a new grace period",
         %{coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "again"}
      {:ok, a} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      {:ok, _} = Tasks.complete_task(a, %{outcome: "done", unpushed_reason: "a test"})
      {:ok, b} = Tasks.start_task(coordinator, %{brief: "b", workspace: spec})
      path = Workspaces.get(a.workspace_id).path
      {:ok, _} = Tasks.archive_task(coordinator, a.id)

      # Its grace period ends while the other task still works there.
      assert Cleanup.sweep(days_later(8)) == [a.id]
      assert File.dir?(path)
      {:ok, _} = Tasks.unarchive_task(coordinator, a.id)
      {:ok, again} = Tasks.archive_task(coordinator, a.id)
      assert again.cleaned_up_at == nil
      assert %DateTime{} = Cleanup.removal_due(again)
      assert Sessions.get_session(b.id).status != "archived"
    end

    test "can be kept as a named workspace while it is archived",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      finish_and_archive(coordinator, task)
      name = "kept-#{System.unique_integer([:positive])}"

      assert {:ok, %Workspace{type: "named"} = named} =
               Tasks.promote_workspace(coordinator, task.id, name)

      # The clean-up leaves a named workspace alone.
      assert Cleanup.sweep(days_later(8)) == [task.id]
      assert File.dir?(named.path)
    end

    test "an unarchive that comes first stops a removal", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      archived = finish_and_archive(coordinator, task)
      {:ok, _} = Tasks.unarchive_task(coordinator, task.id)

      assert Cleanup.clean_up(task.id, archived.archived_at) == :skipped
      assert File.dir?(workspace.path)
    end

    test "a sweep that read an earlier archive leaves a new grace period alone",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)

      # The sweep selects the archive, which is due, and the user unarchives
      # and archives again before it gets to the task.
      first = finish_and_archive(coordinator, task)
      {:ok, _} = Tasks.unarchive_task(coordinator, task.id)
      {:ok, second} = Tasks.archive_task(coordinator, task.id)
      refute second.archived_at == first.archived_at

      assert Cleanup.clean_up(task.id, first.archived_at) == :skipped
      assert File.dir?(workspace.path)
      assert %Session{cleaned_up_at: nil} = Sessions.get_session(task.id)

      # So does a removal at archive, with 0 days, that waited until then.
      {:ok, 0} = Preferences.put_archive_days(0)
      :ok = Cleanup.after_archive(first)
      assert File.dir?(workspace.path)

      :ok = Cleanup.after_archive(second)
      refute File.exists?(workspace.path)
    end

    test "with 0 days goes when the task is archived", %{coordinator: coordinator} do
      {:ok, 0} = Preferences.put_archive_days(0)
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)

      finish_and_archive(coordinator, task)

      refute File.exists?(workspace.path)
      assert %Session{cleaned_up_at: %DateTime{}} = Sessions.get_session(task.id)
    end

    test "goes early when the disk is low on space", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      finish_and_archive(coordinator, task)

      assert Cleanup.sweep() == []

      # More than the whole disk free is never there.
      with_archive_config(low_disk_percent: 101)
      assert Cleanup.low_disk?()
      assert Cleanup.sweep() == [task.id]
      refute File.exists?(workspace.path)
    end

    test "the scratch area's own time waits for the grace period",
         %{coordinator: coordinator} do
      {:ok, 30} = Preferences.put_archive_days(30)
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      finish_and_archive(coordinator, task)

      assert Workspaces.sweep(days_later(8)) == []
      assert File.dir?(workspace.path)
    end

    test "removed by its own time before the archive is not said to be kept",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
      workspace = Workspaces.get(task.workspace_id)

      # The task is finished and not archived when the area's time runs out.
      expired = DateTime.add(DateTime.utc_now(), workspace.ttl + 60, :second)
      assert workspace.id in Enum.map(Workspaces.sweep(expired), & &1.id)
      refute File.exists?(workspace.path)

      {:ok, archived} = Tasks.archive_task(coordinator, task.id)
      assert %Session{cleaned_up_at: %DateTime{}, files_removed_at: %DateTime{}} = archived
      assert Cleanup.removal_due(archived) == nil
      assert Cleanup.sweep(days_later(8)) == []
    end
  end

  describe "a task with no workspace" do
    test "keeps the directory it started in for the grace period",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "none"}})
      dir = Workspaces.private_dir(task.id)
      File.mkdir_p!(dir)

      finish_and_archive(coordinator, task)
      assert File.dir?(dir)

      assert Cleanup.sweep(days_later(8)) == [task.id]
      refute File.exists?(dir)
    end

    test "an unarchive waits for a removal under way, and the new archive says what is left",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "none"}})
      dir = Workspaces.private_dir(task.id)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "notes.txt"), "x")
      first = finish_and_archive(coordinator, task)
      workspace = Workspaces.get(task.workspace_id)
      parent = self()

      # Something holds the workspace's lock, so the removal, which has the
      # session's own lock by then, waits inside its last check.
      holder =
        spawn(fn ->
          Workspaces.lock(workspace, fn ->
            send(parent, :holding)

            receive do
              :go -> :ok
            end
          end)
        end)

      assert_receive :holding
      cleanup = Task.async(fn -> Cleanup.clean_up(task.id, first.archived_at, days_later(8)) end)
      Process.sleep(50)

      # The user unarchives and archives again meanwhile. Neither can come
      # between the removal's check and its delete.
      cycle =
        Task.async(fn ->
          {:ok, _} = Tasks.unarchive_task(coordinator, task.id)
          Tasks.archive_task(coordinator, task.id)
        end)

      assert Task.yield(cycle, 200) == nil
      assert Sessions.get_session(task.id).archived_at == first.archived_at

      send(holder, :go)
      assert Task.await(cleanup) == :ok
      assert {:ok, second} = Task.await(cycle)
      refute second.archived_at == first.archived_at

      # The files went in the first archive, and the second one says so: it
      # promises nothing it cannot keep.
      refute File.exists?(dir)

      assert %Session{cleaned_up_at: %DateTime{}, files_removed_at: %DateTime{}} =
               now = Sessions.get_session(task.id)

      assert Cleanup.removal_due(now) == nil
    end

    test "a mark that the files are gone is for the archive it names",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "none"}})
      File.mkdir_p!(Workspaces.private_dir(task.id))
      first = finish_and_archive(coordinator, task)
      {:ok, _} = Tasks.unarchive_task(coordinator, task.id)
      {:ok, second} = Tasks.archive_task(coordinator, task.id)

      refute Sessions.files_removed(task.id, first.archived_at, true)
      assert %Session{files_removed_at: nil} = Sessions.get_session(task.id)
      refute "files_removed" in types(task)
      assert Sessions.files_removed(task.id, second.archived_at, true)
    end

    test "archived again once its directory is gone is not said to be kept",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "none"}})
      dir = Workspaces.private_dir(task.id)
      File.mkdir_p!(dir)
      finish_and_archive(coordinator, task)
      {:ok, _} = Tasks.unarchive_task(coordinator, task.id)

      # As a clean-up from before `files_removed_at` left it: the directory
      # gone, and nothing on the session to say so.
      File.rm_rf!(dir)
      {:ok, again} = Tasks.archive_task(coordinator, task.id)

      assert %Session{files_removed_at: %DateTime{}, cleaned_up_at: %DateTime{}} = again
      assert Cleanup.removal_due(again) == nil
    end
  end

  describe "a worktree" do
    test "is kept and in use while its archived task is in the grace period",
         %{coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "repo", repo: "app"}})

      workspace = Workspaces.get(task.workspace_id)
      finish_and_archive(coordinator, task)

      assert Workspaces.release(workspace) == {:kept, :in_use}
      assert Workspaces.sweep(days_later(30)) == []
      assert File.dir?(workspace.path)

      assert Cleanup.sweep(days_later(8)) == [task.id]
      refute File.exists?(workspace.path)
    end

    test "a new task on the branch works in the kept worktree",
         %{source: source, coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "one"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      path = Workspaces.get(first.workspace_id).path
      finish_and_archive(coordinator, first)

      # The branch is checked out in the kept worktree, and the new task
      # gets that worktree rather than a refusal from git.
      {:ok, second} = Tasks.start_task(coordinator, %{brief: "b", workspace: spec})
      assert second.workspace_id == first.workspace_id
      assert git!(path, ["branch", "--show-current"]) == "one"

      # The first task's grace period ends while the second works there,
      # and its log does not say that its files are gone.
      assert Cleanup.sweep(days_later(8)) == [first.id]
      assert File.dir?(path)
      assert last_event(first, "workspace_kept").payload["reason"] == "in_use"
      refute "files_removed" in types(first)
      assert %Session{files_removed_at: nil} = Sessions.get_session(first.id)

      # Each sweep tries again, and says nothing more while it is kept.
      assert Cleanup.sweep(days_later(9)) == []
      assert Enum.count(types(first), &(&1 == "workspace_kept")) == 1

      finish_and_archive(coordinator, second)
      assert Cleanup.sweep(days_later(8)) == [second.id]
      refute File.exists?(path)
      assert git!(source, ["branch", "--list", "one"]) =~ "one"

      # Both are now said to be removed.
      assert "files_removed" in types(first)
      assert "files_removed" in types(second)
      assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(first.id)

      # And the branch has a new worktree after that.
      {:ok, third} = Tasks.start_task(coordinator, %{brief: "c", workspace: spec})
      assert third.workspace_id != first.workspace_id
    end

    test "kept with another branch checked out is not given out for its old one",
         %{coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "one"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      path = Workspaces.get(first.workspace_id).path
      git!(path, ["switch", "--quiet", "--create", "two"])
      finish_and_archive(coordinator, first)

      {:ok, second} = Tasks.start_task(coordinator, %{brief: "b", workspace: spec})
      refute second.workspace_id == first.workspace_id
      assert git!(Workspaces.get(second.workspace_id).path, ["branch", "--show-current"]) == "one"

      # The kept worktree is known by the branch it has now.
      assert %Workspace{branch: "two", path: ^path} = Workspaces.get(first.workspace_id)
      assert git!(path, ["branch", "--show-current"]) == "two"
    end

    test "whose branch was switched while a task waited for it fails that task",
         %{coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "waiting"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      workspace = Workspaces.get(first.workspace_id)

      {:ok, waiting} =
        Sessions.create_session(%{
          kind: "worker",
          name: "b",
          harness: first.harness,
          workspace_id: workspace.id
        })

      git!(workspace.path, ["switch", "--quiet", "--create", "elsewhere"])

      assert {:ok, %Session{status: "failed"}} = Sessions.start(waiting.id)
      assert last_event(waiting, "workspace_not_ready").payload["reason"] =~ "elsewhere"
    end

    test "relabelled for another request still fails a task that waited for the old branch",
         %{coordinator: coordinator} do
      File.mkdir_p!(Paths.get(:config))
      File.write!(Policy.path(), "---\ndelegation:\n  reuse: new\n---\n")
      on_exit(fn -> File.rm_rf!(Paths.get(:config)) end)

      spec = %{type: "repo", repo: "app", branch: "original"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})

      assert {:ok, %{task: waiting, decision: "queued"}} =
               Tasks.delegate(coordinator, %{brief: "b", workspace: spec})

      assert waiting.workspace_id == first.workspace_id
      path = Workspaces.get(first.workspace_id).path

      # The first task switches the worktree to another branch, and a new
      # request for the old one gets a worktree of its own.
      git!(path, ["switch", "--quiet", "--create", "different"])
      {:ok, third} = Tasks.start_task(coordinator, %{brief: "c", workspace: spec})
      refute third.workspace_id == first.workspace_id
      assert %Workspace{branch: "different"} = Workspaces.get(first.workspace_id)

      # The waiting task asked for the old branch, which its worktree no
      # longer has, whatever the row says now.
      {:ok, _} = Tasks.complete_task(first, %{outcome: "done", unpushed_reason: "a test"})
      wait_until(fn -> Sessions.get_session(waiting.id).status == "failed" end)
      assert last_event(waiting, "workspace_not_ready").payload["reason"] =~ "different"
    end

    test "whose directory went without its row saying so is replaced",
         %{source: source, coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "vanished"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      workspace = Workspaces.get(first.workspace_id)

      {:ok, waiting} =
        Sessions.create_session(%{
          kind: "worker",
          name: "b",
          harness: first.harness,
          workspace_id: workspace.id,
          branch: "vanished"
        })

      finish_and_archive(coordinator, first)

      # The server stopped after git removed the worktree and before the
      # row was marked.
      git!(source, ["worktree", "remove", workspace.path])
      assert %Workspace{removed_at: nil} = Workspaces.get(workspace.id)

      # A task that was waiting there is not started in nothing.
      assert {:ok, %Session{status: "failed"}} = Sessions.start(waiting.id)
      assert last_event(waiting, "workspace_not_ready").payload["reason"] =~ "no longer there"

      # A new task on the branch gets a new worktree, and the row is put
      # right.
      {:ok, second} = Tasks.start_task(coordinator, %{brief: "c", workspace: spec})
      refute second.workspace_id == workspace.id
      path = Workspaces.get(second.workspace_id).path
      assert git!(path, ["branch", "--show-current"]) == "vanished"
      assert %Workspace{removed_at: %DateTime{}} = Workspaces.get(workspace.id)
    end

    test "relabelled, takes a request for its new branch into no task that asked for the old",
         %{coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "first"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      workspace = Workspaces.get(first.workspace_id)

      {:ok, waiting} =
        Sessions.create_session(%{
          kind: "worker",
          name: "b",
          harness: first.harness,
          workspace_id: workspace.id,
          branch: "first"
        })

      # The first task moves the worktree to another branch, and a request
      # for the old one has the row relabelled.
      git!(workspace.path, ["switch", "--quiet", "--create", "second"])
      {:ok, _} = Tasks.start_task(coordinator, %{brief: "c", workspace: spec})
      assert %Workspace{branch: "second"} = Workspaces.get(workspace.id)

      assert {:ok, %{decision: decision, task: task}} =
               Tasks.delegate(coordinator, %{brief: "d", workspace: %{spec | branch: "second"}})

      refute decision == "joined"
      refute task.id in [first.id, waiting.id]
      assert %Session{branch: "second", workspace_id: workspace_id} = task
      assert workspace_id == workspace.id
    end

    test "an agent that has gone is not resumed on another branch",
         %{coordinator: coordinator} do
      Joseph.Harness.Fake.observe()
      spec = %{type: "repo", repo: "app", branch: "resumed"}
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      :ok = Sessions.signal(task.id, "turn_ended", %{})
      assert %Session{status: "idle"} = Sessions.get_session(task.id)

      # Its agent has gone, and the worktree has another branch now.
      git!(Workspaces.get(task.workspace_id).path, ["switch", "--quiet", "--create", "moved"])
      Joseph.Harness.Fake.exited(true)
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "carry on")

      refute_received {:harness, :resume, _id, _input}
      assert %Session{status: "failed"} = Sessions.get_session(task.id)
      assert last_event(task, "workspace_not_ready").payload["reason"] =~ "moved"
    end

    test "missing but still held by git is not given up",
         %{source: source, coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "locked"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      workspace = Workspaces.get(first.workspace_id)
      {:ok, _} = Tasks.complete_task(first, %{outcome: "done", unpushed_reason: "a test"})

      # The worktree is locked, as on a disk that is not mounted, and its
      # directory is not there.
      git!(source, ["worktree", "lock", workspace.path])
      File.rm_rf!(workspace.path)

      assert {:error, {:worktree_held, path, "locked"}} =
               Tasks.start_task(coordinator, %{brief: "b", workspace: spec})

      assert path == workspace.path
      assert %Workspace{removed_at: nil} = Workspaces.get(workspace.id)
      assert Workspaces.explain({:worktree_held, path, "locked"}) =~ "git still holds"

      # Once git lets it go, the branch gets a new worktree.
      git!(source, ["worktree", "unlock", workspace.path])
      {:ok, second} = Tasks.start_task(coordinator, %{brief: "c", workspace: spec})
      refute second.workspace_id == workspace.id
      assert %Workspace{removed_at: %DateTime{}} = Workspaces.get(workspace.id)
    end

    test "kept for uncommitted work is in use again after an unarchive",
         %{coordinator: coordinator} do
      {:ok, 0} = Preferences.put_archive_days(0)

      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "repo", repo: "app"}})

      workspace = Workspaces.get(task.workspace_id)
      File.write!(Path.join(workspace.path, "README.md"), "changed\n")
      finish_and_archive(coordinator, task)
      assert last_event(task, "workspace_kept").payload["reason"] =~ "modified or untracked"

      {:ok, %Session{status: "completed"}} = Tasks.unarchive_task(coordinator, task.id)
      commit!(workspace.path, "second")

      assert Workspaces.release(Workspaces.get(workspace.id)) == {:kept, :in_use}
      assert Workspaces.sweep() == []
      assert File.dir?(workspace.path)
    end

    test "shared by two archived tasks stays when one is unarchived",
         %{coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "shared"}
      {:ok, a} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      {:ok, _} = Tasks.complete_task(a, %{outcome: "done"})
      {:ok, b} = Tasks.start_task(coordinator, %{brief: "b", workspace: spec})
      assert a.workspace_id == b.workspace_id
      path = Workspaces.get(a.workspace_id).path

      {:ok, _} = Tasks.archive_task(coordinator, a.id)
      finish_and_archive(coordinator, b)
      {:ok, _} = Tasks.unarchive_task(coordinator, a.id)

      assert Cleanup.sweep(days_later(8)) == [b.id]
      assert File.dir?(path)
      assert last_event(b, "workspace_kept").payload["reason"] == "in_use"
      assert Workspaces.sweep(days_later(30)) == []
      assert File.dir?(path)
    end
  end

  describe "races" do
    test "a removal waits for a task that is taking the kept worktree",
         %{coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "race"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      workspace = Workspaces.get(first.workspace_id)
      archived = finish_and_archive(coordinator, first)

      # A new task has found the kept worktree and is being created in it
      # when the first task's grace period ends.
      {cleanup, second} =
        Workspaces.occupy(workspace, fn workspace ->
          cleanup =
            Task.async(fn -> Cleanup.clean_up(first.id, archived.archived_at, days_later(8)) end)

          Process.sleep(50)
          assert Task.yield(cleanup, 0) == nil

          {:ok, second} =
            Sessions.create_session(%{kind: "worker", name: "b", workspace_id: workspace.id})

          {cleanup, second}
        end)

      assert Task.await(cleanup) == :ok
      assert File.dir?(workspace.path)
      assert last_event(first, "workspace_kept").payload["reason"] == "in_use"
      assert %Workspace{removed_at: nil} = Workspaces.get(second.workspace_id)
    end

    test "a worktree removed before the task is created in it is not given to it",
         %{coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "gone"}
      {:ok, first} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      workspace = Workspaces.get(first.workspace_id)
      finish_and_archive(coordinator, first)
      assert Cleanup.sweep(days_later(8)) == [first.id]

      assert Workspaces.occupy(workspace, fn _ -> flunk("given a removed worktree") end) ==
               {:error, :workspace_removed}
    end

    test "a removal from an old copy of the row leaves a promoted area alone",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      stale = Workspaces.get(task.workspace_id)
      finish_and_archive(coordinator, task)

      # The clean-up has taken the task over and read its workspace when
      # the area is promoted.
      Repo.update_all(from(s in Session, where: s.id == ^task.id),
        set: [cleaned_up_at: DateTime.utc_now()]
      )

      name = "kept-#{System.unique_integer([:positive])}"
      {:ok, named} = Tasks.promote_workspace(coordinator, task.id, name)

      assert Workspaces.release(stale) == {:kept, :named}
      assert File.dir?(named.path)
      assert %Workspace{type: "named", removed_at: nil} = Workspaces.get(named.id)

      # And promoting from an old copy of a removed area is refused.
      {:ok, other} = Tasks.start_task(coordinator, %{brief: "b"})
      old = Workspaces.get(other.workspace_id)
      finish_and_archive(coordinator, other)
      assert Cleanup.sweep(days_later(8)) == [other.id]
      assert Workspaces.promote(old, "late-#{name}") == {:error, :workspace_removed}
    end
  end

  describe "locks" do
    test "promoting waits for a removal without holding up other named workspaces",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
      workspace = Workspaces.get(task.workspace_id)
      name = "promoted-#{System.unique_integer([:positive])}"
      parent = self()

      # Something slow, such as the clean-up removing a big area, holds the
      # area's lock.
      holder =
        spawn(fn ->
          Workspaces.occupy(workspace, fn _workspace ->
            send(parent, :holding)

            receive do
              :go -> :ok
            end
          end)
        end)

      assert_receive :holding
      promote = Task.async(fn -> Workspaces.promote(workspace, name) end)
      Process.sleep(100)

      other = Task.async(fn -> Workspaces.create(%{type: "named", name: "other-#{name}"}) end)
      result = Task.yield(other, 2_000)
      send(holder, :go)

      assert {:ok, {:ok, %Workspace{type: "named"}}} = result
      assert {:ok, %Workspace{type: "named"}} = Task.await(promote)
    end
  end

  describe "a clean-up that did not finish" do
    test "is finished by the next sweep after a restart", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "none"}})
      dir = Workspaces.private_dir(task.id)
      File.mkdir_p!(dir)
      finish_and_archive(coordinator, task)

      # The server stopped after the clean-up marked the task and before
      # it removed anything.
      Repo.update_all(from(s in Session, where: s.id == ^task.id),
        set: [cleaned_up_at: DateTime.utc_now()]
      )

      Cleanup.sweep(days_later(8))
      refute File.exists?(dir)
      assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(task.id)
      assert "files_removed" in types(task)
    end

    test "says nothing is removed while a private directory cannot be",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "none"}})
      dir = Workspaces.private_dir(task.id)
      stuck = Path.join(dir, "stuck")
      File.mkdir_p!(stuck)
      File.write!(Path.join(stuck, "file"), "x")
      File.chmod!(stuck, 0o500)
      on_exit(fn -> File.chmod(stuck, 0o700) end)
      finish_and_archive(coordinator, task)

      assert Cleanup.sweep(days_later(8)) == [task.id]
      assert File.exists?(Path.join(stuck, "file"))
      refute "files_removed" in types(task)
      assert last_event(task, "files_kept")
      assert %Session{files_removed_at: nil} = session = Sessions.get_session(task.id)
      assert Cleanup.removal_due(session) == nil

      File.chmod!(stuck, 0o700)
      assert Cleanup.sweep(days_later(9)) == []
      refute File.exists?(dir)
      assert "files_removed" in types(task)
    end

    test "waits again when the grace period has been made longer",
         %{coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "repo", repo: "app"}})

      workspace = Workspaces.get(task.workspace_id)
      File.write!(Path.join(workspace.path, "README.md"), "changed\n")
      archived = finish_and_archive(coordinator, task)

      assert Cleanup.sweep(days_later(8)) == [task.id]
      assert last_event(task, "workspace_kept")

      # The user keeps archived files longer now, and the work is committed.
      {:ok, 30} = Preferences.put_archive_days(30)
      commit!(workspace.path, "second")

      assert Cleanup.sweep(days_later(9)) == []
      assert File.dir?(workspace.path)
      assert %Session{cleaned_up_at: nil} = session = Sessions.get_session(task.id)
      assert Cleanup.removal_due(session) == DateTime.add(archived.archived_at, 30 * 86_400)
    end

    test "a named workspace's task is not logged as having its files removed",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      finish_and_archive(coordinator, task)
      {:ok, _} = Tasks.promote_workspace(coordinator, task.id, "kept-#{task.id}")

      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)

      log = capture_log(fn -> assert Cleanup.sweep(days_later(8)) == [task.id] end)
      refute log =~ "Removed the files of archived session #{task.id}"
      refute "files_removed" in types(task)
    end

    test "the hourly sweep logs as removed only files that are gone",
         %{coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "logged"}
      {:ok, a} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      {:ok, _} = Tasks.complete_task(a, %{outcome: "done", unpushed_reason: "a test"})
      {:ok, b} = Tasks.start_task(coordinator, %{brief: "b", workspace: spec})
      {:ok, _} = Tasks.archive_task(coordinator, a.id)
      over(a)

      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)

      # The first task's grace period is over, and its worktree is kept
      # while the second works there.
      log =
        capture_log(fn ->
          Joseph.Workspaces.Sweeper.handle_info(:sweep, {:timer.hours(1), nil})
        end)

      refute log =~ "Removed the files of archived session #{a.id}"

      assert %Session{cleaned_up_at: %DateTime{}, files_removed_at: nil} =
               Sessions.get_session(a.id)

      finish_and_archive(coordinator, b)
      over(b)

      log =
        capture_log(fn ->
          Joseph.Workspaces.Sweeper.handle_info(:sweep, {:timer.hours(1), nil})
        end)

      assert log =~ "Removed the files of archived session #{a.id}"
      assert log =~ "Removed the files of archived session #{b.id}"
    end

    test "writes the mark and the event that the files are gone together",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      finish_and_archive(coordinator, task)
      assert Cleanup.sweep(days_later(8)) == [task.id]

      %Session{files_removed_at: at} = Sessions.get_session(task.id)
      event = last_event(task, "files_removed")
      assert %DateTime{} = at
      assert abs(DateTime.diff(event.inserted_at, at, :millisecond)) < 1_000

      # Asked again, it marks nothing and writes nothing.
      refute Sessions.files_removed(task.id, at_archive(task), true)
      assert Enum.count(types(task), &(&1 == "files_removed")) == 1
    end
  end

  describe "a directory that went behind the server's back" do
    test "a worktree removed with git is marked removed and its files gone",
         %{source: source, coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "repo", repo: "app"}})

      workspace = Workspaces.get(task.workspace_id)
      archived = finish_and_archive(coordinator, task)
      assert Cleanup.removal_due(archived) != nil

      # An agent elsewhere takes the branch, as one did on joseph.
      git!(source, ["worktree", "remove", "--force", workspace.path])
      refute File.exists?(workspace.path)

      assert [%Workspace{id: id, removed_at: %DateTime{}}] = Workspaces.sweep_missing()
      assert id == workspace.id
      refute Enum.any?(Workspaces.list(), &(&1.id == workspace.id))
      refute git!(source, ["worktree", "list", "--porcelain"]) =~ workspace.path
      assert last_event(task, "workspace_removed").payload["reason"] == "missing"

      # Well inside the grace period, the session no longer keeps files.
      assert Cleanup.settle_gone() == [task.id]

      assert %Session{files_removed_at: %DateTime{}, cleaned_up_at: %DateTime{}} =
               session = Sessions.get_session(task.id)

      assert Cleanup.removal_due(session) == nil

      # Once only.
      assert Workspaces.sweep_missing() == []
      assert Cleanup.settle_gone() == []
      assert Cleanup.sweep(days_later(8)) == []
    end

    test "the sweeper puts a deleted scratch area right", %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      finish_and_archive(coordinator, task)
      File.rm_rf!(workspace.path)

      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log(fn ->
          Joseph.Workspaces.Sweeper.handle_info(:sweep, {:timer.hours(1), nil})
        end)

      assert log =~ "Workspace #{workspace.path} was gone"
      assert %Workspace{removed_at: %DateTime{}} = Workspaces.get(workspace.id)
      assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(task.id)
    end

    test "leaves a workspace that is there, in use, or on a missing disk",
         %{coordinator: coordinator} do
      # There.
      {:ok, kept} = Tasks.start_task(coordinator, %{brief: "a"})
      finish_and_archive(coordinator, kept)

      # Gone, but a task still open works there.
      {:ok, open} = Tasks.start_task(coordinator, %{brief: "b"})
      open_workspace = Workspaces.get(open.workspace_id)
      File.rm_rf!(open_workspace.path)

      # Gone with its parent, as on a disk that is not mounted.
      {:ok, unmounted} = Workspaces.create(%{type: "scratch"})
      gone = Path.join([System.tmp_dir!(), "joseph-test", "unmounted-#{unmounted.id}", "area"])

      Repo.update_all(from(w in Workspace, where: w.id == ^unmounted.id), set: [path: gone])

      assert Workspaces.sweep_missing() == []
      assert Workspaces.get(kept.workspace_id).removed_at == nil
      assert Workspaces.get(open.workspace_id).removed_at == nil
      assert Workspaces.get(unmounted.id).removed_at == nil
      assert Cleanup.settle_gone() == []
    end
  end

  describe "the migrations' backfills" do
    alias Joseph.Repo.Migrations.{SessionsBranch, SessionsFilesRemovedAt}

    # `mix test` migrates first, which may have loaded the migrations
    # already. They are loaded when the tests run, not when they compile.
    defp backfill(module, file) do
      unless Code.ensure_loaded?(module) do
        Code.require_file("priv/repo/migrations/#{file}", File.cwd!())
      end

      Repo.query!(apply(module, :backfill, []))
    end

    test "leave a directory a task with no workspace started in to the sweep",
         %{coordinator: coordinator} do
      {:ok, none} = Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "none"}})
      dir = Workspaces.private_dir(none.id)
      File.mkdir_p!(dir)
      {:ok, scratch} = Tasks.start_task(coordinator, %{brief: "b"})
      finish_and_archive(coordinator, none)
      finish_and_archive(coordinator, scratch)
      assert Cleanup.sweep(days_later(8)) |> Enum.sort() == Enum.sort([none.id, scratch.id])

      # As the clean-up before `files_removed_at` left them: the workspace
      # of type none marked removed, and the directory still there.
      File.mkdir_p!(dir)

      Repo.update_all(from(s in Session, where: s.id in ^[none.id, scratch.id]),
        set: [files_removed_at: nil]
      )

      backfill(SessionsFilesRemovedAt, "20261217090000_sessions_files_removed_at.exs")
      assert %Workspace{removed_at: %DateTime{}} = Workspaces.get(none.workspace_id)
      assert %Session{files_removed_at: nil} = Sessions.get_session(none.id)
      assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(scratch.id)

      Cleanup.sweep(days_later(9))
      refute File.exists?(dir)
      assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(none.id)
    end

    test "gives a task the branch its worktree names", %{coordinator: coordinator} do
      spec = %{type: "repo", repo: "app", branch: "named-branch"}
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: spec})
      {:ok, plain} = Tasks.start_task(coordinator, %{brief: "b"})
      assert %Session{branch: "named-branch"} = Sessions.get_session(task.id)

      Repo.update_all(from(s in Session, where: s.id == ^task.id), set: [branch: nil])
      backfill(SessionsBranch, "20261219090000_sessions_branch.exs")

      assert %Session{branch: "named-branch"} = Sessions.get_session(task.id)
      assert %Session{branch: nil} = Sessions.get_session(plain.id)
    end
  end

  describe "low disk space" do
    # A `df` that reports the scratch areas' disk, whose name has spaces in
    # it, as `scratch` says, and every other path as `other` says.
    defp fake_df(scratch, other) do
      dir = Path.join(System.tmp_dir!(), "joseph-test/df-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      script = Path.join(dir, "df")

      line = fn
        :low, source, mount -> "#{source} 1000 980 20 98% #{mount}"
        :fine, source, mount -> "#{source} 1000 100 900 10% #{mount}"
      end

      File.write!(script, """
      #!/bin/sh
      for last; do :; done
      echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
      case "$last" in
        #{Paths.get(:scratch)}*) echo "#{line.(scratch, "scratch disk", "/mnt/scratch disk")}" ;;
        *) echo "#{line.(other, "/dev/sda1", "/")}" ;;
      esac
      """)

      File.chmod!(script, 0o755)
      on_exit(fn -> File.rm_rf(dir) end)
      with_archive_config(df: script, low_disk_percent: 10)
    end

    defp scratch_and_worktree(coordinator) do
      {:ok, scratch} = Tasks.start_task(coordinator, %{brief: "a"})

      {:ok, worktree} =
        Tasks.start_task(coordinator, %{brief: "b", workspace: %{type: "repo", repo: "app"}})

      finish_and_archive(coordinator, scratch)
      finish_and_archive(coordinator, worktree)
      {Workspaces.get(scratch.workspace_id), Workspaces.get(worktree.workspace_id)}
    end

    test "on the scratch areas' disk removes only what is on it",
         %{coordinator: coordinator} do
      fake_df(:low, :fine)
      {scratch, worktree} = scratch_and_worktree(coordinator)

      assert Cleanup.low_disk?(Paths.get(:scratch))
      refute Cleanup.low_disk?()
      assert [_] = Cleanup.sweep()
      refute File.exists?(scratch.path)
      assert File.dir?(worktree.path)
    end

    test "on the workspaces' disk leaves the scratch areas alone",
         %{coordinator: coordinator} do
      fake_df(:fine, :low)
      {scratch, worktree} = scratch_and_worktree(coordinator)

      assert [_] = Cleanup.sweep()
      assert File.dir?(scratch.path)
      refute File.exists?(worktree.path)
    end

    test "an archive is left alone once its disk has room again",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      finish_and_archive(coordinator, task)

      # Short of space when the sweep first looks, and not when it looks
      # again before it removes anything.
      dir = Path.join(System.tmp_dir!(), "joseph-test/df-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      count = Path.join(dir, "count")
      File.write!(count, "0")
      script = Path.join(dir, "df")

      File.write!(script, """
      #!/bin/sh
      for last; do :; done
      echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
      case "$last" in
        #{Paths.get(:scratch)}*)
          n=$(cat #{count}); echo $((n + 1)) > #{count}
          if [ "$n" = 0 ]; then
            echo "scratch 1000 980 20 98% /mnt/scratch"
          else
            echo "scratch 1000 100 900 10% /mnt/scratch"
          fi ;;
        *) echo "/dev/sda1 1000 100 900 10% /" ;;
      esac
      """)

      File.chmod!(script, 0o755)
      on_exit(fn -> File.rm_rf(dir) end)
      with_archive_config(df: script, low_disk_percent: 10)

      assert Cleanup.sweep() == []
      assert File.dir?(workspace.path)
      assert %Session{cleaned_up_at: nil} = Sessions.get_session(task.id)
    end

    # A `df` that reports every path on one disk, short of space or not as
    # the file it returns says at the time.
    defp switchable_df(state) do
      dir = Path.join(System.tmp_dir!(), "joseph-test/df-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      file = Path.join(dir, "state")
      File.write!(file, Atom.to_string(state))
      script = Path.join(dir, "df")

      File.write!(script, """
      #!/bin/sh
      echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
      case "$(cat #{file})" in
        low) echo "/dev/sda1 1000 980 20 98% /" ;;
        *) echo "/dev/sda1 1000 100 900 10% /" ;;
      esac
      """)

      File.chmod!(script, 0o755)
      on_exit(fn -> File.rm_rf(dir) end)
      with_archive_config(df: script, low_disk_percent: 10)
      file
    end

    test "a removal is called off when the disk has room by the time it holds the locks",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      finish_and_archive(coordinator, task)
      state = switchable_df(:low)
      parent = self()

      # The sweep finds the disk short of space and waits for the area's
      # lock, and the disk has room again before it gets it.
      holder =
        spawn(fn ->
          Workspaces.lock(workspace, fn ->
            send(parent, :holding)

            receive do
              :go -> :ok
            end
          end)
        end)

      assert_receive :holding
      sweep = Task.async(fn -> Cleanup.sweep() end)
      Process.sleep(100)
      assert Task.yield(sweep, 0) == nil
      File.write!(state, "fine")
      send(holder, :go)

      assert Task.await(sweep) == []
      assert File.dir?(workspace.path)
      assert %Session{cleaned_up_at: nil, files_removed_at: nil} = Sessions.get_session(task.id)
    end

    test "a removal the low disk allowed and that could not finish is not finished later",
         %{coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "repo", repo: "app"}})

      workspace = Workspaces.get(task.workspace_id)
      File.write!(Path.join(workspace.path, "README.md"), "changed\n")
      finish_and_archive(coordinator, task)
      state = switchable_df(:low)

      # Kept for its work that is not committed, and the task keeps its
      # files until its own time.
      assert Cleanup.sweep() == []
      assert File.dir?(workspace.path)
      assert %Session{cleaned_up_at: nil} = session = Sessions.get_session(task.id)
      assert %DateTime{} = Cleanup.removal_due(session)

      # The work is committed and the disk has room again: nothing goes.
      commit!(workspace.path, "second")
      File.write!(state, "fine")
      assert Cleanup.sweep() == []
      assert Workspaces.sweep() == []
      assert File.dir?(workspace.path)

      # Short of space again, it goes.
      File.write!(state, "low")
      assert Cleanup.sweep() == [task.id]
      refute File.exists?(workspace.path)
    end

    test "the notice counts only the archives whose files went",
         %{coordinator: coordinator} do
      {:ok, scratch} = Tasks.start_task(coordinator, %{brief: "a"})

      {:ok, dirty} =
        Tasks.start_task(coordinator, %{brief: "b", workspace: %{type: "repo", repo: "app"}})

      File.write!(Path.join(Workspaces.get(dirty.workspace_id).path, "README.md"), "changed\n")
      finish_and_archive(coordinator, scratch)
      finish_and_archive(coordinator, dirty)
      switchable_df(:low)

      level = Logger.level()
      Logger.configure(level: :notice)
      on_exit(fn -> Logger.configure(level: level) end)

      log = capture_log(fn -> assert Cleanup.sweep() == [scratch.id] end)
      assert log =~ "removed early the files of 1 archived tasks"
    end

    test "a df that does not answer is logged, and nothing goes early" do
      dir = Path.join(System.tmp_dir!(), "joseph-test/df-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      script = Path.join(dir, "df")
      File.write!(script, "#!/bin/sh\nsleep 30\n")
      File.chmod!(script, 0o755)
      on_exit(fn -> File.rm_rf(dir) end)
      with_archive_config(df: script, low_disk_percent: 10, df_timeout: 200)

      log = capture_log(fn -> refute Cleanup.low_disk?() end)
      assert log =~ "Could not read the free space"
      assert log =~ "no answer within 200 ms"
    end

    test "df's line is read from its numbers, whatever the names hold" do
      output = """
      Filesystem 1024-blocks Used Available Capacity Mounted on
      my disk 9 1000 600 400 60% /mnt/my disk 2
      """

      assert Cleanup.parse_df(output) == {:ok, %{size: 1000, free: 400, mount: "/mnt/my disk 2"}}
      assert Cleanup.parse_df("nothing\nuseful here") == :error
    end
  end

  describe "unarchive" do
    test "a session archived before the log said where from comes back completed" do
      session = running_session()
      {:ok, _} = Sessions.set_status(session.id, "completed")
      [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, session.id)
      :ok = GenServer.stop(pid)

      # As an archive written before status_changed recorded `from`.
      session
      |> Ecto.Changeset.change(status: "archived", archived_at: DateTime.utc_now())
      |> Repo.update!()

      assert {:ok, %Session{status: "completed", archived_at: nil}} =
               Sessions.unarchive(session.id)
    end

    test "a call queued behind an archive is answered by the archived session" do
      session = running_session()
      {:ok, _} = Sessions.set_status(session.id, "completed")
      [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, session.id)

      # The archive is handled, the process stops, and the call that waited
      # in its mailbox goes to a new one.
      :ok = :sys.suspend(pid)
      archive = Task.async(fn -> Sessions.archive(session.id) end)
      wait_for_queue(pid, 1)

      append =
        Task.async(fn ->
          Sessions.append_event(session.id, %{type: "note", sender: "server", payload: %{}})
        end)

      wait_for_queue(pid, 2)
      :ok = :sys.resume(pid)

      assert {:ok, %Session{status: "archived"}} = Task.await(archive)
      assert {:ok, %{type: "note"}} = Task.await(append)
      assert %Session{status: "archived"} = Sessions.get_session(session.id)
    end

    test "waits for a removal of the session's files to finish" do
      session = running_session()
      {:ok, _} = Sessions.set_status(session.id, "completed")
      {:ok, _} = Sessions.archive(session.id)
      parent = self()

      holder =
        spawn(fn ->
          Cleanup.holding(session.id, fn ->
            send(parent, :holding)

            receive do
              :go -> :ok
            end
          end)
        end)

      assert_receive :holding
      unarchive = Task.async(fn -> Sessions.unarchive(session.id) end)
      assert Task.yield(unarchive, 200) == nil

      send(holder, :go)
      assert {:ok, %Session{status: "completed"}} = Task.await(unarchive)
    end
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries > 0 -> Process.sleep(5) && wait_until(fun, tries - 1)
      true -> flunk("waited in vain")
    end
  end

  defp wait_for_queue(pid, length, tries \\ 200) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, ^length} ->
        :ok

      _ when tries > 0 ->
        Process.sleep(5)
        wait_for_queue(pid, length, tries - 1)

      other ->
        flunk("the session's mailbox never held #{length} messages: #{inspect(other)}")
    end
  end
end
