defmodule Joseph.Sessions.CleanupSandboxTest do
  # The folders of a session's sandbox at the clean-up of its files: they
  # go with the files, and the files are not said to be gone before they
  # are.
  use Joseph.DataCase

  import Ecto.Query
  import ExUnit.CaptureLog
  import Joseph.SessionHelpers

  alias Joseph.Preferences
  alias Joseph.Sandbox
  alias Joseph.Sessions
  alias Joseph.Sessions.{Cleanup, Session}
  alias Joseph.Tasks
  alias Joseph.Workspaces

  setup do
    stop_sessions_on_exit()
    {:ok, 7} = Preferences.put_archive_days(7)
    %{coordinator: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  defp finish_and_archive(coordinator, task) do
    {:ok, _} = Tasks.complete_task(task, %{outcome: "done", unpushed_reason: "a test"})
    {:ok, archived} = Tasks.archive_task(coordinator, task.id)
    archived
  end

  defp days_later(days), do: DateTime.add(DateTime.utc_now(), days * 86_400 + 60, :second)

  defp types(session), do: session.id |> Sessions.list_events() |> Enum.map(& &1.type)

  # The folders a sandboxed start leaves for the session, with a file in
  # the home, and the mark on its row that a start sets before them.
  defp sandbox(session) do
    Repo.update_all(from(s in Session, where: s.id == ^session.id), set: [sandbox: true])
    folders(session)
  end

  defp folders(session) do
    folder = Path.dirname(Sandbox.home(session.id))
    File.mkdir_p!(Path.join(folder, "tmp"))
    File.mkdir_p!(Path.join(folder, "home/.cache"))
    File.write!(Path.join(folder, "home/.cache/notes"), "x")

    on_exit(fn ->
      for dir <- Path.wildcard(Path.join(folder, "home/*"), match_dot: true),
          do: File.chmod(dir, 0o700)

      File.rm_rf!(folder)
    end)

    folder
  end

  # A folder in the home that cannot be emptied, as a tool's read-only
  # cache is.
  defp stick(folder) do
    stuck = Path.join(folder, "home/.cache")
    File.chmod!(stuck, 0o500)
    stuck
  end

  test "the sandbox's folders go with a scratch area", %{coordinator: coordinator} do
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
    workspace = Workspaces.get(task.workspace_id)
    folder = sandbox(task)
    finish_and_archive(coordinator, task)

    # They are kept for the grace period, as the area is.
    assert Cleanup.sweep(days_later(6)) == []
    assert File.dir?(folder)

    assert Cleanup.sweep(days_later(8)) == [task.id]
    refute File.exists?(workspace.path)
    refute File.exists?(folder)
    assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(task.id)
    assert List.last(types(task)) == "files_removed"
  end

  test "a scratch area's files are not said to be gone while the sandbox's folders are left",
       %{coordinator: coordinator} do
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
    workspace = Workspaces.get(task.workspace_id)
    folder = sandbox(task)
    stuck = stick(folder)
    finish_and_archive(coordinator, task)

    log = capture_log(fn -> assert Cleanup.sweep(days_later(8)) == [task.id] end)
    assert log =~ "Could not remove the sandbox's folders of archived session #{task.id}"

    # The area is gone, and the clean-up still holds the session.
    refute File.exists?(workspace.path)
    assert File.exists?(Path.join(stuck, "notes"))

    assert %Session{cleaned_up_at: %DateTime{}, files_removed_at: nil} =
             Sessions.get_session(task.id)

    refute "files_removed" in types(task)

    # Every sweep tries again, and the one that gets them away says so.
    capture_log(fn -> assert Cleanup.sweep(days_later(9)) == [] end)
    assert %Session{files_removed_at: nil} = Sessions.get_session(task.id)

    File.chmod!(stuck, 0o700)
    assert Cleanup.sweep(days_later(9)) == []
    refute File.exists?(folder)
    assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(task.id)
    assert List.last(types(task)) == "files_removed"
  end

  test "the same for a task with no workspace of its own", %{coordinator: coordinator} do
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "none"}})
    dir = Workspaces.private_dir(task.id)
    File.mkdir_p!(dir)
    folder = sandbox(task)
    stuck = stick(folder)
    finish_and_archive(coordinator, task)

    capture_log(fn -> assert Cleanup.sweep(days_later(8)) == [task.id] end)
    refute File.exists?(dir)
    assert File.dir?(stuck)

    assert %Session{cleaned_up_at: %DateTime{}, files_removed_at: nil} =
             Sessions.get_session(task.id)

    File.chmod!(stuck, 0o700)
    assert Cleanup.sweep(days_later(9)) == []
    refute File.exists?(folder)
    assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(task.id)
  end

  test "an archive does not say the files are gone while the sandbox's folders are there",
       %{coordinator: coordinator} do
    # A scratch area that went by its own time before the archive.
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
    {:ok, _} = Tasks.complete_task(task, %{outcome: "done"})
    workspace = Workspaces.get(task.workspace_id)
    folder = sandbox(task)
    expired = DateTime.add(DateTime.utc_now(), workspace.ttl + 60, :second)
    assert workspace.id in Enum.map(Workspaces.sweep(expired), & &1.id)

    {:ok, archived} = Tasks.archive_task(coordinator, task.id)
    assert %Session{files_removed_at: nil} = archived
    assert File.dir?(folder)

    # The area is gone, so there is nothing to keep them for.
    Cleanup.sweep()
    refute File.exists?(folder)
    assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(task.id)

    # A task with no workspace of its own, whose directory is gone.
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "b", workspace: %{type: "none"}})
    File.rm_rf!(Workspaces.private_dir(task.id))
    folder = sandbox(task)
    archived = finish_and_archive(coordinator, task)
    assert %Session{files_removed_at: nil, cleaned_up_at: nil} = archived

    assert Cleanup.sweep(days_later(8)) == [task.id]
    refute File.exists?(folder)
    assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(task.id)

    # With no sandbox either, nothing is kept and the archive says so.
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "c", workspace: %{type: "none"}})
    File.rm_rf!(Workspaces.private_dir(task.id))
    archived = finish_and_archive(coordinator, task)
    assert %Session{files_removed_at: %DateTime{}, cleaned_up_at: %DateTime{}} = archived
  end

  test "what is at that path for a session that had no sandbox is left alone",
       %{coordinator: coordinator} do
    # A scratch area, whose files go at the end of the grace period.
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
    workspace = Workspaces.get(task.workspace_id)
    folder = folders(task)
    finish_and_archive(coordinator, task)
    assert Cleanup.sweep(days_later(8)) == [task.id]
    refute File.exists?(workspace.path)
    assert File.exists?(Path.join(folder, "home/.cache/notes"))
    assert %Session{files_removed_at: %DateTime{}} = Sessions.get_session(task.id)

    # A task with nothing of its own, whose archive looks for files left.
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "b", workspace: %{type: "none"}})
    File.rm_rf!(Workspaces.private_dir(task.id))
    folder = folders(task)
    archived = finish_and_archive(coordinator, task)
    assert %Session{files_removed_at: %DateTime{}} = archived
    assert File.exists?(Path.join(folder, "home/.cache/notes"))
  end
end
