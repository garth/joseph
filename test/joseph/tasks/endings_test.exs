defmodule Joseph.Tasks.EndingsTest do
  # What becomes of a session's report, artefacts and lost inputs when
  # something goes wrong while it closes. A trigger in the database makes
  # one step fail, as a lock that is held too long or a full disk would.
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SessionHelpers

  alias Joseph.Artefacts
  alias Joseph.Artefacts.Artefact
  alias Joseph.Files
  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Paths
  alias Joseph.Sessions
  alias Joseph.Sessions.{Cleanup, Input, Server, Session}
  alias Joseph.Tasks
  alias Joseph.Tasks.{Ending, Endings}
  alias Joseph.Vault
  alias Joseph.Workspaces

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", name: "Grinder report"})
    dir = Workspaces.get(task.workspace_id).path
    File.write!(Path.join(dir, "report.md"), "# Grinders\n")

    on_exit(fn ->
      File.rm_rf!(Paths.get(:vault))
      Files.remove(task.id)
    end)

    %{coordinator: coordinator, task: task, dir: dir}
  end

  # Makes `what`, such as "INSERT ON inputs", fail until `mend/0`.
  defp break(what, condition \\ "1") do
    Repo.query!("""
    CREATE TRIGGER broken BEFORE #{what} WHEN #{condition}
    BEGIN SELECT RAISE(ABORT, 'broken by the test'); END
    """)
  end

  defp mend, do: Repo.query!("DROP TRIGGER broken")

  defp complete(task),
    do: Tasks.complete_task(task, %{outcome: "All ground.", artefacts: ["report.md"]})

  # The session closes and whoever closed it goes no further.
  defp close_only(task, status \\ "completed") do
    ending = %{
      type: "task_#{status}",
      sender: "session/#{task.id}",
      payload: %{outcome: "All ground.", reason: nil},
      artefacts: if(status == "completed", do: ["report.md"], else: []),
      before: nil
    }

    {:ok, _session} = Sessions.finish(task.id, status, %{}, ending)
  end

  defp status(session), do: Sessions.get_session(session.id).status

  defp count(session, type),
    do: session.id |> Sessions.list_events() |> Enum.count(&(&1.type == type))

  defp reports(session, type) do
    for %Input{body: body} <- Sessions.list_inputs(session.id),
        {:ok, %{"type" => ^type} = report} <- [Jason.decode(body)],
        do: report["payload"]
  end

  defp artefacts(task), do: Artefacts.list(session_id: task.id)

  defp owed(session) do
    case Repo.get_by(Ending, session_id: session.id) do
      nil -> []
      ending -> ending.owed |> Map.keys() |> Enum.sort()
    end
  end

  defp wait_until(fun, tries \\ 1_000) do
    unless fun.() do
      if tries == 0, do: flunk("the wait ran out")
      Process.sleep(5)
      wait_until(fun, tries - 1)
    end
  end

  # Everything about the end of the task is there, once.
  defp assert_finished(task, coordinator) do
    assert status(task) == "completed"
    assert count(task, "task_completed") == 1
    assert count(task, "artefacts_stored") == 1
    assert [%{"outcome" => "All ground."}] = reports(coordinator, "task_completed")
    assert [%Artefact{path: "report.md", kind: "file"} = artefact] = artefacts(task)
    assert File.read!(Artefacts.location(artefact)) == "# Grinders\n"
    assert owed(task) == []
  end

  describe "complete_task" do
    test "stores and reports once, however often it is repeated",
         %{coordinator: coordinator, task: task} do
      for _ <- 1..3, do: assert({:ok, %{status: "completed"}} = complete(task))
      assert_finished(task, coordinator)
    end

    test "leaves the task open when its event cannot be written",
         %{coordinator: coordinator, task: task} do
      break("INSERT ON events", "NEW.type = 'task_completed'")
      capture_log(fn -> assert {_, _} = catch_exit(complete(task)) end)

      assert status(task) == "running"
      assert reports(coordinator, "task_completed") == []
      assert artefacts(task) == []

      mend()
      assert {:ok, _} = complete(task)
      assert_finished(task, coordinator)
    end

    test "leaves the task open when what it owes cannot be written down",
         %{coordinator: coordinator, task: task} do
      break("INSERT ON task_endings")
      capture_log(fn -> assert {_, _} = catch_exit(complete(task)) end)

      assert status(task) == "running"
      assert count(task, "task_completed") == 0

      mend()
      assert {:ok, _} = complete(task)
      assert_finished(task, coordinator)
    end

    test "is finished by the server when it got no further than closing the task",
         %{coordinator: coordinator, task: task} do
      close_only(task)

      assert status(task) == "completed"
      assert count(task, "task_completed") == 1
      assert owed(task) == ["artefacts", "report"]
      assert reports(coordinator, "task_completed") == []

      assert Endings.check() == %{}
      assert_finished(task, coordinator)
    end

    test "is finished by a repeat when it got no further than closing the task",
         %{coordinator: coordinator, task: task} do
      close_only(task)
      assert {:ok, %{task: %{status: "completed"}}} = repeat(task)
      assert_finished(task, coordinator)
    end

    test "is finished when its caller goes away while the session is slow",
         %{coordinator: coordinator, task: task} do
      pid = GenServer.whereis(Server.via(task.id))
      :sys.suspend(pid)
      {caller, ref} = spawn_monitor(fn -> complete(task) end)

      wait_until(fn ->
        {:messages, messages} = Process.info(pid, :messages)
        Enum.any?(messages, &match?({:"$gen_call", _, {:set_status, "completed", _, _, _}}, &1))
      end)

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
      :sys.resume(pid)
      :sys.get_state(pid)

      assert owed(task) == ["artefacts", "report"]
      Endings.check()
      assert_finished(task, coordinator)
    end

    test "is finished after its session's process has gone",
         %{coordinator: coordinator, task: task} do
      close_only(task)
      pid = GenServer.whereis(Server.via(task.id))
      :sys.get_state(pid)
      :ok = GenServer.stop(pid, :shutdown)

      Endings.check()
      assert_finished(task, coordinator)
    end

    test "reports although the artefacts cannot be recorded, and records them later",
         %{coordinator: coordinator, task: task} do
      break("INSERT ON artefacts")
      log = capture_log(fn -> assert {:ok, %{status: "completed"}} = complete(task) end)
      assert log =~ "is not settled and will be tried again"

      assert [_] = reports(coordinator, "task_completed")
      assert owed(task) == ["artefacts"]
      assert count(task, "artefacts_stored") == 0

      mend()
      Endings.check()
      assert_finished(task, coordinator)
    end

    test "records no artefact twice when the event that goes with them fails",
         %{coordinator: coordinator, task: task} do
      break("INSERT ON events", "NEW.type = 'artefacts_stored'")
      capture_log(fn -> assert {:ok, _} = complete(task) end)
      assert artefacts(task) == []

      mend()
      assert {:ok, _} = complete(task)
      assert_finished(task, coordinator)
      # The copy of the first try was written over, so its name is free.
      assert [%{vault_path: path}] = artefacts(task)
      assert Path.basename(path) == "report.md"
    end

    test "stores its artefacts although the report cannot be queued, and reports later",
         %{coordinator: coordinator, task: task} do
      break("INSERT ON inputs")
      capture_log(fn -> assert {:ok, _} = complete(task) end)

      assert [_] = artefacts(task)
      assert owed(task) == ["report"]

      mend()
      assert {:ok, _} = complete(task)
      assert_finished(task, coordinator)
    end

    test "does nothing twice when it is not known that it was done",
         %{coordinator: coordinator, task: task} do
      break("DELETE ON task_endings")
      capture_log(fn -> assert {:ok, _} = complete(task) end)
      assert [_] = reports(coordinator, "task_completed")
      assert owed(task) == ["report"]

      mend()
      Endings.check()
      assert_finished(task, coordinator)
    end

    test "does not report again to a conversation that follows the one that was told",
         %{coordinator: coordinator, task: task} do
      break("DELETE ON task_endings")
      capture_log(fn -> assert {:ok, _} = complete(task) end)
      mend()

      # The conversation reads it, so it is not handed on.
      :ok = Sessions.signal(coordinator.id, "turn_ended")
      {:ok, _} = Sessions.cancel(coordinator.id, %{reason: "new conversation"})
      next = running_session(%{kind: "coordinator", name: "coordinator"})

      Endings.check()
      assert_finished(task, coordinator)
      assert reports(next, "task_completed") == []
    end

    test "keeps the report for the next conversation when there is none",
         %{coordinator: coordinator, task: task} do
      {:ok, _} = Sessions.cancel(coordinator.id, %{reason: "new conversation"})
      assert capture_log(fn -> assert {:ok, _} = complete(task) end) == ""
      assert owed(task) == ["report"]

      next = running_session(%{kind: "coordinator", name: "coordinator"})
      Endings.check()
      assert_finished(task, next)
    end

    test "writes nothing more once the task is archived", %{task: task} do
      assert {:ok, _} = complete(task)
      {:ok, archived} = Sessions.archive(task.id, %{})
      events = length(Sessions.list_events(task.id))

      assert {:error, {:closed, "archived"}} = complete(archived)
      assert length(Sessions.list_events(task.id)) == events
    end
  end

  test "whether a report was sent is looked up by its key, not by reading every input" do
    query = "SELECT 1 FROM inputs WHERE sender = 'session/x' AND idempotency_key = 'y'"
    %{rows: rows} = Repo.query!("EXPLAIN QUERY PLAN " <> query)
    plan = rows |> List.flatten() |> Enum.filter(&is_binary/1) |> Enum.join(" ")
    assert plan =~ "SEARCH inputs"
    assert plan =~ "sender=? AND idempotency_key=?"
  end

  # Its file cannot be read until `readable/1`.
  describe "an artefact that cannot be copied" do
    setup %{dir: dir} do
      path = Path.join(dir, "report.md")
      File.chmod!(path, 0o000)
      on_exit(fn -> File.chmod(path, 0o600) end)
      %{path: path}
    end

    defp readable(path), do: File.chmod!(path, 0o600)

    # The end of the task was this many seconds ago.
    defp ended(task, seconds) do
      at = DateTime.add(DateTime.utc_now(), -seconds)
      Repo.update_all(from(s in Session, where: s.id == ^task.id), set: [ended_at: at])
    end

    test "is tried again, and the report waits for it",
         %{coordinator: coordinator, task: task, path: path} do
      log = capture_log(fn -> assert {:ok, %{status: "completed"}} = complete(task) end)
      assert log =~ "an artefact could not be copied (:eacces)"
      refute log =~ "report.md"

      assert owed(task) == ["artefacts", "report"]
      assert artefacts(task) == []
      assert count(task, "artefacts_stored") == 0
      assert reports(coordinator, "task_completed") == []

      readable(path)
      Endings.check()
      assert_finished(task, coordinator)
      assert [%{"needs_attention" => []}] = needs_attention(coordinator)
    end

    test "is given up after five tries, which the report, the event and the log say",
         %{coordinator: coordinator, task: task} do
      log =
        capture_log(fn ->
          assert {:ok, _} = complete(task)
          seen = Enum.reduce(1..3, %{}, fn _, seen -> Endings.check(seen) end)
          assert owed(task) == ["artefacts", "report"]
          assert reports(coordinator, "task_completed") == []
          assert Endings.check(seen) == %{}
        end)

      assert log =~ "1 artefact of #{task.id} could not be copied in 5 tries"
      refute log =~ "report.md"
      assert owed(task) == []

      assert [%Artefact{kind: "note", path: "report.md", vault_path: nil}] = artefacts(task)
      assert [%{"needs_attention" => [text]}] = needs_attention(coordinator)
      assert text =~ "could not copy `report.md`"
      assert text =~ ":eacces"

      assert [%{"path" => "report.md", "reason" => ":eacces"}] =
               for(
                 %{type: "artefacts_stored", payload: payload} <- Sessions.list_events(task.id),
                 entry <- payload["not_copied"],
                 do: entry
               )

      # Nothing more comes of it.
      Endings.check()
      assert {:ok, _} = complete(task)
      assert count(task, "artefacts_stored") == 1
      assert length(reports(coordinator, "task_completed")) == 1
    end

    test "is tried as often whatever number of tries the task writes beside it",
         %{coordinator: coordinator, task: task} do
      for tries <- ["x", -1_000, 4], do: assert_counted_from_none(coordinator, tries)

      capture_log(fn ->
        artefacts = [%{"path" => "report.md", "tries" => "x", "reason" => "mine"}]
        {:ok, _} = Tasks.complete_task(task, %{outcome: "Done.", artefacts: artefacts})
        for _ <- 1..4, do: Endings.check()
      end)

      assert [%Artefact{kind: "note"}] = artefacts(task)
      assert owed(task) == []
    end

    defp assert_counted_from_none(coordinator, tries) do
      {:ok, task} = Tasks.start_task(coordinator, %{brief: "b", name: "Another"})
      path = Path.join(Workspaces.get(task.workspace_id).path, "report.md")
      File.write!(path, "# Burrs\n")
      File.chmod!(path, 0o000)

      capture_log(fn ->
        artefacts = [%{"path" => "report.md", "tries" => tries}]
        {:ok, _} = Tasks.complete_task(task, %{outcome: "Done.", artefacts: artefacts})
      end)

      assert [%{"tries" => 1}] = Endings.owed(task.id, "artefacts")
      readable(path)
      Endings.check()
      assert [%Artefact{kind: "file"}] = artefacts(task)
    end

    test "is not given up sooner because the task repeats its call",
         %{task: task, path: path} do
      Application.put_env(:joseph, :artefact_tries_apart, 20)
      on_exit(fn -> Application.put_env(:joseph, :artefact_tries_apart, 0) end)

      capture_log(fn -> for _ <- 1..10, do: assert({:ok, _} = complete(task)) end)
      assert [%{"tries" => 1, "tried_at" => at} = entry] = Endings.owed(task.id, "artefacts")

      # Half a minute later it is another try.
      Endings.leave_artefacts!(task.id, [%{entry | "tried_at" => at - 30}])
      capture_log(fn -> for _ <- 1..3, do: Endings.check() end)
      assert [%{"tries" => 2}] = Endings.owed(task.id, "artefacts")

      # One that succeeds is never too early.
      readable(path)
      assert {:ok, _} = complete(task)
      assert [%Artefact{kind: "file"}] = artefacts(task)
    end

    test "does not hold back the ones that can be",
         %{task: task, dir: dir, path: path} do
      File.write!(Path.join(dir, "data.csv"), "a,b")

      capture_log(fn ->
        {:ok, _} =
          Tasks.complete_task(task, %{
            outcome: "Done.",
            artefacts: [%{path: "report.md", summary: "The report"}, "data.csv"]
          })
      end)

      assert [%Artefact{path: "data.csv", kind: "file"}] = artefacts(task)

      # The task may tidy up after itself while the other is still tried.
      File.rm!(Path.join(dir, "data.csv"))
      readable(path)
      Endings.check()

      assert ["data.csv", "report.md"] = task |> artefacts() |> Enum.map(& &1.path) |> Enum.sort()
      assert Enum.all?(artefacts(task), &(&1.kind == "file"))
      assert "The report" in Enum.map(artefacts(task), & &1.summary)
      assert owed(task) == []
    end

    test "stays a failure when its file goes away meanwhile",
         %{coordinator: coordinator, task: task, path: path} do
      capture_log(fn ->
        assert {:ok, _} = complete(task)
        File.rm!(path)
        for _ <- 1..4, do: Endings.check()
      end)

      assert [%{"needs_attention" => [text]}] = needs_attention(coordinator)
      assert text =~ "no longer there"
    end

    test "holds the report back for a few minutes at most",
         %{coordinator: coordinator, task: task, path: path} do
      capture_log(fn -> assert {:ok, _} = complete(task) end)
      ended(task, 6 * 60)
      capture_log(fn -> Endings.check() end)

      assert [%{"needs_attention" => [text]}] = needs_attention(coordinator)
      assert text =~ "has not been able to copy `report.md`"
      # No second report follows, so this one must not leave it at that.
      assert text =~ "sends no word of how that ended"
      assert text =~ "list_artefacts"
      assert owed(task) == ["artefacts"]

      readable(path)
      Endings.check()
      assert [%Artefact{kind: "file"}] = artefacts(task)
      assert length(reports(coordinator, "task_completed")) == 1
    end

    test "is not taken for whole when it is a directory with a part that cannot be read",
         %{task: task, dir: dir} do
      closed = Path.join(dir, "site/closed")
      File.mkdir_p!(closed)
      File.write!(Path.join(dir, "site/index.html"), "hi")
      File.chmod!(closed, 0o000)
      on_exit(fn -> File.chmod(closed, 0o700) end)

      capture_log(fn ->
        {:ok, _} = Tasks.complete_task(task, %{outcome: "Done.", artefacts: ["site"]})
      end)

      assert artefacts(task) == []
      assert owed(task) == ["artefacts", "report"]
    end

    test "leaves nothing of a directory in the store until the whole of it can be copied",
         %{task: task, dir: dir} do
      site = Path.join(dir, "site")
      File.mkdir_p!(site)
      File.write!(Path.join(site, "a.html"), "a")
      closed = Path.join(site, "b.html")
      File.write!(closed, "b")
      File.chmod!(closed, 0o000)

      capture_log(fn ->
        {:ok, _} = Tasks.complete_task(task, %{outcome: "Done.", artefacts: ["site"]})
      end)

      assert in_store() == []

      # As a server that stopped in the middle of a copy would leave it.
      left = Path.join([Vault.dir(:artefacts), store_folder(task), "site", "a.html"])
      File.mkdir_p!(Path.dirname(left))
      File.write!(left, "a")

      File.rm!(Path.join(site, "a.html"))
      readable(closed)
      Endings.check()

      assert [%Artefact{kind: "directory"} = artefact] = artefacts(task)
      assert File.ls!(Artefacts.location(artefact)) == ["b.html"]
      assert in_store() == ["b.html"]
    end

    test "leaves alone a directory it is part of that has been copied",
         %{task: task, dir: dir} do
      sub = Path.join(dir, "site/sub")
      File.mkdir_p!(sub)
      File.write!(Path.join(sub, "a.html"), "first")

      capture_log(fn ->
        {:ok, _} = Tasks.complete_task(task, %{outcome: "Done.", artefacts: ["site"]})
      end)

      assert [site] = artefacts(task)

      # The part comes later, as one that could not be copied at first does.
      File.write!(Path.join(sub, "a.html"), "second")
      session = Sessions.get_session(task.id)
      assert {[part], []} = Artefacts.copy(session, ["site/sub"], session.ended_at)

      assert File.read!(Path.join(Artefacts.location(site), "sub/a.html")) == "first"
      assert File.read!(Path.join(Artefacts.location(part), "a.html")) == "second"
    end

    defp in_store do
      Vault.dir(:artefacts)
      |> Path.join("**")
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(&Path.basename/1)
    end

    defp store_folder(task) do
      date = task.id |> Sessions.get_session() |> Map.fetch!(:ended_at) |> DateTime.to_date()
      "#{date}/Grinder-report-#{String.slice(task.id, 0, 8)}"
    end

    test "keeps the scratch area it is in past the area's own time",
         %{task: task, dir: dir, path: path} do
      capture_log(fn -> assert {:ok, _} = complete(task) end)
      later = DateTime.add(DateTime.utc_now(), 365 * 86_400)
      Workspaces.sweep(later)
      assert File.exists?(dir)

      readable(path)
      Endings.check()
      Workspaces.sweep(later)
      refute File.exists?(dir)
    end

    defp needs_attention(coordinator),
      do:
        Enum.map(reports(coordinator, "task_completed"), &Map.put_new(&1, "needs_attention", []))
  end

  describe "the files of an archived task" do
    test "stay until its artefacts are stored", %{coordinator: coordinator, task: task, dir: dir} do
      break("INSERT ON artefacts")
      capture_log(fn -> assert {:ok, _} = complete(task) end)
      {:ok, _} = Tasks.archive_task(coordinator, task.id)
      Cleanup.sweep()
      assert File.exists?(Path.join(dir, "report.md"))

      mend()
      Endings.check()
      assert_finished_archived(task)
      Cleanup.sweep()
      refute File.exists?(dir)
      assert [artefact] = artefacts(task)
      assert File.read!(Artefacts.location(artefact)) == "# Grinders\n"
    end

    defp assert_finished_archived(task) do
      assert status(task) == "archived"
      assert owed(task) == []
      assert count(task, "artefacts_stored") == 1
    end
  end

  describe "a task that fails" do
    test "by its own word is reported once, by the server if it has to",
         %{coordinator: coordinator, task: task} do
      break("INSERT ON inputs")
      capture_log(fn -> assert {:ok, _} = Tasks.fail_task(task, "The mill broke.") end)
      assert status(task) == "failed"
      assert count(task, "task_failed") == 1
      assert reports(coordinator, "task_failed") == []

      mend()
      Endings.check()
      assert {:ok, _} = Tasks.fail_task(task, "The mill broke.")
      assert [%{"reason" => "The mill broke."}] = reports(coordinator, "task_failed")
      assert count(task, "task_failed") == 1
      assert owed(task) == []
    end

    test "because its harness failed is reported later if it has to be",
         %{coordinator: coordinator} do
      task = running_session(%{harness: "claude-code", parent_id: coordinator.id})
      {:ok, _} = Sessions.set_status(task.id, "idle")
      Fake.fail([:send])
      break("INSERT ON inputs", "NEW.sender LIKE 'session/%'")
      capture_log(fn -> Sessions.send_input(task.id, %{body: "one", sender: "user"}) end)
      assert status(task) == "failed"
      assert "report" in owed(task)

      mend()
      Endings.check()
      Endings.check()
      assert [%{"reason" => "harness_error" <> _}] = reports(coordinator, "task_failed")
      assert owed(task) == []
    end

    test "tells the sender of what its agent never read, later if it has to",
         %{coordinator: coordinator, task: task} do
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "use the coarse setting")
      break("INSERT ON inputs")
      capture_log(fn -> {:ok, _} = Sessions.set_status(task.id, "failed") end)
      assert owed(task) == ["inputs"]

      mend()
      Endings.check()
      Endings.check()

      assert [%{"reason" => "failed", "inputs" => inputs}] =
               reports(coordinator, "input_undelivered")

      assert Enum.any?(inputs, &(&1["body"] =~ "use the coarse setting"))
      # The state it was in before the task failed.
      assert Enum.all?(inputs, &(&1["state"] != "undelivered"))
      assert owed(task) == []
    end
  end

  describe "a task that is cancelled" do
    test "tells of the input it had, later if it has to", %{coordinator: coordinator, task: task} do
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "use the coarse setting")
      break("INSERT ON inputs")
      capture_log(fn -> {:ok, _} = Sessions.cancel(task.id, %{sender: "user"}) end)
      assert status(task) == "cancelled"

      mend()
      Endings.check()
      Endings.check()
      assert [%{"reason" => "cancelled"}] = reports(coordinator, "input_undelivered")
      assert owed(task) == []
    end

    test "is not told to whoever cancelled it", %{coordinator: coordinator, task: task} do
      {:ok, _} = Tasks.send_to_task(coordinator, task.id, "use the coarse setting")
      {:ok, _} = Sessions.cancel(task.id, %{sender: "session/#{coordinator.id}"})
      assert reports(coordinator, "input_undelivered") == []
      assert owed(task) == []
    end
  end

  describe "the watch" do
    test "settles what it finds when it starts", %{coordinator: coordinator, task: task} do
      close_only(task)
      start_supervised!({Endings.Watch, 60_000})
      :sys.get_state(Endings.Watch)
      assert_finished(task, coordinator)
    end

    test "tries again, and logs a problem once", %{coordinator: coordinator, task: task} do
      close_only(task)
      break("DELETE ON task_endings")

      log =
        capture_log(fn ->
          pid = start_supervised!({Endings.Watch, 60_000})
          for _ <- 1..3, do: send(pid, :check)
          :sys.get_state(pid)
        end)

      # The text of the report is in what failed, and not in the line.
      assert [line] = for(l <- String.split(log, "\n"), l =~ "will be tried again", do: l)
      refute line =~ "All ground."

      mend()
      send(Endings.Watch, :check)
      :sys.get_state(Endings.Watch)
      assert_finished(task, coordinator)
    end
  end

  defp repeat(task), do: Tools.call(task, "complete_task", %{"outcome" => "All ground."})
end
