defmodule Joseph.ArchiveGraceTest do
  # The grace period after an archive, on a real git repository in the
  # temporary directory.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Paths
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

      # Archived again, a new grace period starts, with nothing left to remove.
      {:ok, again} = Tasks.archive_task(coordinator, task.id)
      assert again.cleaned_up_at == nil
      assert Cleanup.sweep(days_later(8)) == [task.id]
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
      finish_and_archive(coordinator, task)
      {:ok, _} = Tasks.unarchive_task(coordinator, task.id)

      assert Cleanup.clean_up(task.id) == :skipped
      assert File.dir?(workspace.path)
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

      # The first task's grace period ends while the second works there.
      assert Cleanup.sweep(days_later(8)) == [first.id]
      assert File.dir?(path)
      assert last_event(first, "workspace_kept").payload["reason"] == "in_use"

      finish_and_archive(coordinator, second)
      assert Cleanup.sweep(days_later(8)) == [second.id]
      refute File.exists?(path)
      assert git!(source, ["branch", "--list", "one"]) =~ "one"

      # And the branch has a new worktree after that.
      {:ok, third} = Tasks.start_task(coordinator, %{brief: "c", workspace: spec})
      assert third.workspace_id != first.workspace_id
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

    test "queued behind an archive is answered by the archived session" do
      session = running_session()
      {:ok, _} = Sessions.set_status(session.id, "completed")
      [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, session.id)

      # The archive is handled, the process stops, and the unarchive that
      # waited in its mailbox goes to a new one.
      :ok = :sys.suspend(pid)
      archive = Task.async(fn -> Sessions.archive(session.id) end)
      wait_for_queue(pid, 1)
      unarchive = Task.async(fn -> Sessions.unarchive(session.id) end)
      wait_for_queue(pid, 2)
      :ok = :sys.resume(pid)

      assert {:ok, %Session{status: "archived"}} = Task.await(archive)
      assert {:ok, %Session{status: "completed"}} = Task.await(unarchive)
      assert %Session{status: "completed"} = Sessions.get_session(session.id)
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
