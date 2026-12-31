defmodule Joseph.AutoArchiveTest do
  # The archive the server makes by itself of tasks that finished long ago,
  # on a real git repository in the temporary directory.
  use Joseph.DataCase

  import Ecto.Query
  import Joseph.SessionHelpers

  alias Joseph.Paths
  alias Joseph.Preferences
  alias Joseph.Repo
  alias Joseph.Sessions
  alias Joseph.Sessions.{AutoArchive, Cleanup, Session}
  alias Joseph.Tasks
  alias Joseph.Tasks.Ending
  alias Joseph.Workspaces

  @pr "https://github.com/example/app/pull/12"

  setup do
    stop_sessions_on_exit()

    base =
      Path.join(System.tmp_dir!(), "joseph-test/auto-#{System.unique_integer([:positive])}")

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

    Application.put_env(:joseph, :repos, %{"app" => source})

    on_exit(fn ->
      Application.delete_env(:joseph, :repos)
      Application.put_env(:joseph, :gh, false)
      File.rm_rf!(base)
      File.rm_rf!(Path.join(Paths.get(:workspaces), "app"))
    end)

    {:ok, 7} = Preferences.put_archive_days(7)
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    %{base: base, coordinator: coordinator}
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp days_later(days), do: DateTime.add(DateTime.utc_now(), days * 86_400 + 60, :second)

  defp status(task), do: Sessions.get_session(task.id).status

  defp sweep(now), do: now |> AutoArchive.sweep() |> elem(0)

  # A task with no workspace: nothing of it is on disk to think about.
  defp plain_task(coordinator, name \\ "plain") do
    {:ok, task} =
      Tasks.start_task(coordinator, %{brief: "a", name: name, workspace: %{type: "none"}})

    task
  end

  defp done(task) do
    {:ok, session} = Tasks.complete_task(task, %{outcome: "done", unpushed_reason: "a test"})
    session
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

  defp commit(workspace) do
    File.write!(Path.join(workspace.path, "new.txt"), "work\n")
    git!(workspace.path, ["add", "new.txt"])
    git!(workspace.path, ["commit", "--quiet", "-m", "work"])
  end

  defp push(workspace), do: git!(workspace.path, ["push", "--quiet", "-u", "origin", "HEAD"])

  # A `gh` that answers every call with `state` and notes what it was asked.
  defp gh(base, state) do
    gh = Path.join(base, "gh")

    File.write!(gh, """
    #!/bin/sh
    echo "$@" >> "#{base}/gh-args"
    echo #{state}
    """)

    File.chmod!(gh, 0o755)
    Application.put_env(:joseph, :gh, gh)
  end

  defp set(task, fields),
    do: Repo.update_all(from(s in Session, where: s.id == ^task.id), set: fields)

  describe "the setting" do
    test "is 14 days unless chosen, from 0 to 365, and 0 is never" do
      assert Preferences.default_archive_after_days() == 14
      assert Preferences.archive_after_days() == 14

      assert {:ok, 30} = Preferences.put_archive_after_days(" 30 ")
      assert Preferences.archive_after_days() == 30

      for bad <- [366, -1, "1.5", "soon", 2.0] do
        assert {:error, :invalid} = Preferences.put_archive_after_days(bad)
      end

      assert Preferences.archive_after_days() == 30
      assert {:ok, 0} = Preferences.put_archive_after_days(0)
      assert Preferences.archive_after_days() == 0
      assert {:ok, 14} = Preferences.put_archive_after_days("")
    end

    test "0 archives nothing", %{coordinator: coordinator} do
      task = coordinator |> plain_task() |> done()
      {:ok, 0} = Preferences.put_archive_after_days(0)

      assert AutoArchive.sweep(days_later(400)) == {[], nil}
      assert status(task) == "completed"
    end
  end

  describe "a finished task" do
    test "is archived once the days are over, and nobody is told", %{coordinator: coordinator} do
      task = coordinator |> plain_task() |> done()
      inputs = length(Sessions.list_inputs(coordinator.id))

      assert sweep(days_later(13)) == []
      assert status(task) == "completed"

      assert sweep(days_later(14)) == [task.id]
      assert %Session{status: "archived", ended_at: %DateTime{}} = Sessions.get_session(task.id)

      change =
        task.id
        |> Sessions.list_events()
        |> Enum.filter(&(&1.type == "status_changed"))
        |> List.last()

      assert %{"to" => "archived", "reason" => "auto_archive"} = change.payload
      assert change.sender == "server"
      assert length(Sessions.list_inputs(coordinator.id)) == inputs

      # A second sweep finds nothing left to do.
      assert sweep(days_later(15)) == []
    end

    test "that was cancelled is archived too, and one that failed never is",
         %{coordinator: coordinator} do
      cancelled = plain_task(coordinator, "cancelled")
      {:ok, _} = Tasks.cancel_task(coordinator, cancelled.id)
      failed = plain_task(coordinator, "failed")
      {:ok, _} = Tasks.fail_task(Sessions.get_session(failed.id), "could not")

      assert sweep(days_later(400)) == [cancelled.id]
      assert status(failed) == "failed"
    end

    test "that needs a look, or is still running, is left", %{coordinator: coordinator} do
      marked = coordinator |> plain_task("marked") |> done()
      set(marked, attention: "message_unconfirmed")
      running = plain_task(coordinator, "running")

      assert sweep(days_later(400)) == []
      assert status(marked) == "completed"
      assert status(running) not in ["archived", "completed"]
    end

    # Review of PR #273, finding 10: the archive took the question off the
    # "Needs you" list with nobody having answered it.
    test "about which a question of Joseph's is still open is left", %{coordinator: coordinator} do
      task = coordinator |> plain_task() |> done()
      options = [%{"emoji" => "👍", "label" => "Yes"}, %{"emoji" => "👎", "label" => "No"}]

      {:ok, question} =
        Tasks.notify_user(coordinator, "Roll it out on Monday?", [task.id], options)

      assert sweep(days_later(400)) == []
      assert status(task) == "completed"
      assert Joseph.Needs.open?(coordinator.id, question.seq)

      {:ok, _} = Joseph.Reactions.choose(coordinator, question.seq, "👍")
      assert sweep(days_later(400)) == [task.id]
    end

    test "with something still owed about its ending is left", %{coordinator: coordinator} do
      task = coordinator |> plain_task() |> done()
      ending = Repo.insert!(%Ending{session_id: task.id, owed: %{"artefacts" => ["a.txt"]}})

      assert sweep(days_later(15)) == []
      Repo.delete!(ending)
      assert sweep(days_later(15)) == [task.id]
    end

    test "that was unarchived waits the days again", %{coordinator: coordinator} do
      task = coordinator |> plain_task() |> done()
      set(task, ended_at: DateTime.add(DateTime.utc_now(), -30 * 86_400, :second))

      assert sweep(DateTime.utc_now()) == [task.id]
      {:ok, _} = Sessions.unarchive(task.id)

      assert sweep(DateTime.utc_now()) == []
      assert sweep(days_later(13)) == []
      assert status(task) == "completed"
      assert sweep(days_later(14)) == [task.id]
    end
  end

  describe "a scratch area" do
    test "holds its task in the list until it has gone by its own rule",
         %{coordinator: coordinator} do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "a"})
      workspace = Workspaces.get(task.workspace_id)
      done(task)

      assert AutoArchive.check(Sessions.get_session(task.id), DateTime.utc_now()) ==
               {:keep, :scratch}

      assert sweep(days_later(15)) == []
      assert File.dir?(workspace.path)

      # The policy's scratch_ttl removes it, a week after the task's end.
      assert [_removed] = Workspaces.sweep(days_later(8))
      assert sweep(days_later(15)) == [task.id]
    end
  end

  describe "a named workspace" do
    test "keeps its files when its task is archived", %{coordinator: coordinator} do
      {:ok, task} =
        Tasks.start_task(coordinator, %{brief: "a", workspace: %{type: "named", name: "notes"}})

      workspace = Workspaces.get(task.workspace_id)
      on_exit(fn -> File.rm_rf!(workspace.path) end)
      File.write!(Path.join(workspace.path, "kept.txt"), "kept\n")
      done(task)

      assert sweep(days_later(15)) == [task.id]
      Cleanup.sweep(days_later(60))
      assert File.read!(Path.join(workspace.path, "kept.txt")) == "kept\n"
    end
  end

  describe "a worktree" do
    test "with work that is not committed or not pushed holds its task",
         %{coordinator: coordinator} do
      {task, workspace} = repo_task(coordinator)
      File.write!(Path.join(workspace.path, "draft.txt"), "draft\n")
      done(task)
      session = Sessions.get_session(task.id)

      assert AutoArchive.check(session, DateTime.utc_now()) == {:keep, :unsaved}
      assert sweep(days_later(15)) == []

      File.rm!(Path.join(workspace.path, "draft.txt"))
      commit(workspace)
      assert AutoArchive.check(session, DateTime.utc_now()) == {:keep, :unsaved}
      assert sweep(days_later(15)) == []
      assert status(task) == "completed"

      push(workspace)
      assert sweep(days_later(15)) == [task.id]
    end

    test "is kept for the grace period after the archive, and its branch stays",
         %{coordinator: coordinator} do
      {task, workspace} = repo_task(coordinator)
      commit(workspace)
      push(workspace)
      done(task)

      assert sweep(days_later(15)) == [task.id]
      archived = Sessions.get_session(task.id)
      assert File.dir?(workspace.path)
      assert Cleanup.removal_due(archived) == DateTime.add(archived.archived_at, 7 * 86_400)

      # Unarchiving within that time brings everything back as it was.
      {:ok, _} = Sessions.unarchive(task.id)
      assert Cleanup.sweep(days_later(30)) == []
      assert File.dir?(workspace.path)
    end

    test "that has gone already does not hold its task", %{coordinator: coordinator} do
      {task, workspace} = repo_task(coordinator)
      done(task)
      File.rm_rf!(workspace.path)

      assert sweep(days_later(15)) == [task.id]
    end
  end

  describe "a pull request" do
    setup %{coordinator: coordinator} do
      task = coordinator |> plain_task() |> done()
      set(task, pr_url: @pr)
      %{task: task}
    end

    test "that is open holds its task, and one that is merged or closed does not",
         %{base: base, task: task} do
      gh(base, "OPEN")
      assert sweep(days_later(15)) == []
      assert status(task) == "completed"

      # gh is told the number and the repository, never the address.
      assert File.read!(Path.join(base, "gh-args")) =~
               "pr view 12 --repo example/app --json state"

      gh(base, "MERGED")
      assert sweep(days_later(15)) == [task.id]
    end

    test "whose state gh does not tell holds its task", %{base: base, task: task} do
      # No gh at all, as in the tests' configuration.
      assert Workspaces.pull_request_state(@pr) == :unknown
      assert sweep(days_later(15)) == []

      gh = Path.join(base, "gh")
      File.write!(gh, "#!/bin/sh\necho 'not logged in' >&2\nexit 1\n")
      File.chmod!(gh, 0o755)
      Application.put_env(:joseph, :gh, gh)

      assert sweep(days_later(15)) == []
      assert status(task) == "completed"
    end

    test "is asked about only at an address that is a pull request's on a host gh may reach",
         %{base: base} do
      gh(base, "MERGED")
      System.put_env("GH_TOKEN", "invented")
      on_exit(fn -> System.delete_env("GH_TOKEN") end)

      for url <- [
            "https://git.example.com/example/app/pull/12",
            "http://github.com/example/app/pull/12",
            "https://github.com/example/app/issues/12",
            "https://github.com/example/app/pull/12 --web",
            "https://github.com/example/pull/12",
            nil
          ] do
        assert Workspaces.pull_request_state(url) == :unknown
      end

      refute File.exists?(Path.join(base, "gh-args"))
      assert Workspaces.pull_request_state(@pr <> "/files") == :merged
      assert Workspaces.pull_request_state(@pr) == :merged
    end
  end

  describe "a batch" do
    setup do
      before = Application.get_env(:joseph, :archive)
      Application.put_env(:joseph, :archive, Keyword.put(before, :auto_batch, 2))
      on_exit(fn -> Application.put_env(:joseph, :archive, before) end)
    end

    test "is all a sweep looks at, and the next sweep goes on from there",
         %{coordinator: coordinator} do
      # The two oldest are held by their scratch areas, so the first batch
      # archives nothing. They must not keep the others waiting.
      held =
        for n <- 1..2 do
          {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", name: "held-#{n}"})
          done(task)
          set(task, ended_at: DateTime.add(DateTime.utc_now(), -40 * 86_400 + n, :second))
          task.id
        end

      free =
        for n <- 1..3 do
          task = coordinator |> plain_task("free-#{n}") |> done()
          set(task, ended_at: DateTime.add(DateTime.utc_now(), -30 * 86_400 + n, :second))
          task.id
        end

      now = DateTime.utc_now()

      assert {[], cursor} = AutoArchive.sweep(now)
      assert {_at, id} = cursor
      assert id == List.last(held)

      assert {first, cursor} = AutoArchive.sweep(now, cursor)
      assert first == Enum.take(free, 2)

      # The last batch is short, so the sweep after it starts from the oldest.
      assert {last, nil} = AutoArchive.sweep(now, cursor)
      assert last == Enum.drop(free, 2)
      assert {[], {_at, ^id}} = AutoArchive.sweep(now)
    end
  end
end
