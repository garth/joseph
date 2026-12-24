defmodule Joseph.Sessions.SupervisionTest do
  # Kills and restarts the session supervisor, so nothing else may run
  # at the same time; `Joseph.DataCase` makes every database test
  # synchronous anyway.
  use Joseph.DataCase

  alias Joseph.Harness.Crashing
  alias Joseph.Sessions
  alias Joseph.Sessions.{CrashBudget, Input, Server}

  @moduletag :capture_log

  setup do
    harnesses = Application.get_env(:joseph, :harnesses)
    Application.put_env(:joseph, :harnesses, Map.put(harnesses, "crashing", Crashing))
    on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)
    Crashing.observe()
    :ok
  end

  describe "a session that keeps crashing" do
    test "is failed after its budget, and the other sessions carry on" do
      parent = idle_session()
      sibling = idle_session()
      poisoned = poisoned_session(parent)

      supervisor = Process.whereis(Joseph.Sessions.Supervisor)
      sibling_pid = GenServer.whereis(Server.via(sibling.id))

      assert {:ok, _pid} = Sessions.ensure_started(poisoned.id)

      wait_until(fn -> Sessions.get_session(poisoned.id).status == "failed" end)
      assert_receive {:harness_stopped, id}, 1_000
      assert id == poisoned.id

      {crashes, seconds} = CrashBudget.limit()
      crash = Enum.find(Sessions.list_events(poisoned.id), &(&1.type == "crash_loop"))
      assert crash.payload["crashes"] == crashes
      assert crash.payload["seconds"] == seconds
      assert crash.payload["reason"] =~ "raised RuntimeError"
      # An exception's message can quote what the process was given.
      refute crash.payload["reason"] =~ "the harness is poisoned"

      assert %{payload: %{"from" => "running", "to" => "failed", "reason" => "crash_loop"}} =
               List.last(status_changes(poisoned.id))

      # The session upstream is told, as for any other failure.
      wait_until(fn -> report(parent.id, "task_failed") end)
      assert report(parent.id, "task_failed")["payload"]["reason"] =~ "crash_loop"

      # Nobody else was restarted.
      assert Process.whereis(Joseph.Sessions.Supervisor) == supervisor
      assert GenServer.whereis(Server.via(sibling.id)) == sibling_pid
      assert Process.alive?(sibling_pid)

      # Its process ran once for each crash of its budget, and no more.
      wait_until(fn -> settled?(poisoned.id) end)
      assert runs(poisoned.id) == crashes
      assert CrashBudget.info(poisoned.id).crashes == 0

      # Failed, it recovers nothing and can be started again.
      assert {:ok, pid} = Sessions.ensure_started(poisoned.id)
      assert Process.alive?(pid)
    end

    test "has the same budget when two callers start it at once" do
      poisoned = poisoned_session(idle_session())

      for task <- for(_ <- 1..2, do: Task.async(fn -> Sessions.ensure_started(poisoned.id) end)) do
        assert {:ok, _pid} = Task.await(task)
      end

      wait_until(fn -> Sessions.get_session(poisoned.id).status == "failed" end)
      wait_until(fn -> settled?(poisoned.id) end)

      {crashes, _seconds} = CrashBudget.limit()
      assert runs(poisoned.id) == crashes
    end

    # A start while the process ran used to wipe the budget's record of
    # it, so its crashes were counted from scratch and it ran once more.
    test "keeps counting when a start comes while its process runs" do
      session = idle_session()
      pid = GenServer.whereis(Server.via(session.id))

      assert {:error, {:already_started, ^pid}} =
               DynamicSupervisor.start_child(
                 Joseph.Sessions.Supervisor,
                 CrashBudget.session_spec(session.id)
               )

      {crashes, _seconds} = CrashBudget.limit()

      last =
        Enum.reduce(1..(crashes - 1), pid, fn _crash, pid ->
          kill(pid)
          wait_for_new_process(session.id, pid)
        end)

      kill(last)
      wait_until(fn -> Sessions.get_session(session.id).status == "failed" end)
    end

    test "is restarted after a pause while it is within its budget" do
      put_backoff([150, 150])
      session = idle_session()
      pid = GenServer.whereis(Server.via(session.id))

      kill(pid)

      # The restart waits out its pause.
      wait_until(fn -> CrashBudget.info(session.id).restarting end)
      assert CrashBudget.info(session.id).crashes == 1
      refute GenServer.whereis(Server.via(session.id))

      second = wait_for_new_process(session.id, pid)
      assert Sessions.get_session(session.id).status == "idle"

      # A second crash in a row is not the end of it either.
      kill(second)
      wait_for_new_process(session.id, second)
      assert %{crashes: 2, restarting: false} = CrashBudget.info(session.id)
      assert Sessions.get_session(session.id).status == "idle"
    end

    test "is started at once by a caller during the pause" do
      put_backoff([60_000])
      session = idle_session()
      pid = GenServer.whereis(Server.via(session.id))

      kill(pid)
      wait_until(fn -> CrashBudget.info(session.id).restarting end)
      wait_until(fn -> Registry.lookup(Joseph.Sessions.Registry, session.id) == [] end)

      assert {:ok, new} = Sessions.ensure_started(session.id)
      assert new != pid
      assert %{crashes: 1, restarting: false} = CrashBudget.info(session.id)
    end

    test "is refused while it is being given up" do
      Crashing.hold_stop()
      poisoned = poisoned_session(idle_session())

      assert {:ok, _pid} = Sessions.ensure_started(poisoned.id)
      assert_receive {:harness_stopping, id, stopping}, 2_000
      assert id == poisoned.id

      assert CrashBudget.info(poisoned.id).giving_up
      assert Sessions.ensure_started(poisoned.id) == {:error, :crash_loop}
      assert Sessions.archive(poisoned.id) == {:error, :crash_loop}

      Crashing.release_stop(stopping)
      wait_until(fn -> settled?(poisoned.id) end)
      assert {:ok, _pid} = Sessions.ensure_started(poisoned.id)
    end

    test "reports the input its agent had not read" do
      parent = idle_session()
      poisoned = poisoned_session(parent, input: "before the crashes")

      assert {:ok, _pid} = Sessions.ensure_started(poisoned.id)
      wait_until(fn -> Sessions.get_session(poisoned.id).status == "failed" end)

      assert [%Input{body: "before the crashes", state: "undelivered"}] =
               Sessions.list_inputs(poisoned.id)

      assert %{payload: %{"body" => "before the crashes", "reason" => "failed"}} =
               Enum.find(Sessions.list_events(poisoned.id), &(&1.type == "input_undelivered"))

      wait_until(fn -> report(parent.id, "input_undelivered") end)

      assert [%{"body" => "before the crashes"}] =
               report(parent.id, "input_undelivered")["payload"]["inputs"]
    end
  end

  describe "a session given up while its report cannot be queued" do
    test "is reported by the server later, once" do
      parent = idle_session()
      poisoned = poisoned_session(parent, input: "before the crashes")

      Joseph.Repo.query!("""
      CREATE TRIGGER broken BEFORE INSERT ON inputs
      BEGIN SELECT RAISE(ABORT, 'broken by the test'); END
      """)

      assert {:ok, _pid} = Sessions.ensure_started(poisoned.id)
      wait_until(fn -> settled?(poisoned.id) and status_changes(poisoned.id) != [] end)
      wait_until(fn -> Sessions.get_session(poisoned.id).status == "failed" end)
      wait_until(fn -> settled?(poisoned.id) end)
      assert report(parent.id, "task_failed") == nil

      Joseph.Repo.query!("DROP TRIGGER broken")
      assert Joseph.Tasks.Endings.check() == %{}
      assert Joseph.Tasks.Endings.check() == %{}

      types =
        for input <- Sessions.list_inputs(parent.id), do: Jason.decode!(input.body)["type"]

      assert Enum.sort(types) == ["input_undelivered", "task_failed"]
      assert report(parent.id, "task_failed")["payload"]["reason"] =~ "crash_loop: "
    end
  end

  describe "a process that stops" do
    test "normally, when its session is archived, is not counted or restarted" do
      session = idle_session()
      {:ok, _} = Sessions.cancel(session.id)
      pid = GenServer.whereis(Server.via(session.id))
      ref = Process.monitor(pid)

      assert {:ok, _session} = Sessions.archive(session.id)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

      assert %{crashes: 0, restarting: false} = CrashBudget.info(session.id)
      refute GenServer.whereis(Server.via(session.id))
    end

    test "because its supervisor stopped it is not counted or restarted" do
      session = idle_session()
      pid = GenServer.whereis(Server.via(session.id))
      ref = Process.monitor(pid)

      :ok = DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :shutdown}

      assert %{crashes: 0, restarting: false} = CrashBudget.info(session.id)
      refute GenServer.whereis(Server.via(session.id))
    end

    test "of a closed session is neither restarted, counted nor refused" do
      session = idle_session()
      {:ok, _} = Sessions.cancel(session.id)
      {crashes, _seconds} = CrashBudget.limit()

      for _crash <- 1..(crashes + 1) do
        {:ok, pid} = Sessions.ensure_started(session.id)
        kill(pid)
        wait_until(fn -> CrashBudget.info(session.id) == idle_budget() end)
        refute GenServer.whereis(Server.via(session.id))
      end

      assert {:ok, _session} = Sessions.archive(session.id)
      refute Enum.any?(Sessions.list_events(session.id), &(&1.type == "crash_loop"))
    end
  end

  describe "a crash of the crash budget" do
    test "keeps the counts and the session being given up" do
      Crashing.hold_stop()
      counted = idle_session()
      kill(GenServer.whereis(Server.via(counted.id)))
      wait_until(fn -> GenServer.whereis(Server.via(counted.id)) end)

      poisoned = poisoned_session(idle_session())
      assert {:ok, _pid} = Sessions.ensure_started(poisoned.id)
      assert_receive {:harness_stopping, _id, stopping}, 2_000

      tree = Process.whereis(Joseph.Sessions.Tree)
      budget = Process.whereis(CrashBudget)
      supervisor = Process.whereis(Joseph.Sessions.Supervisor)
      ref = Process.monitor(budget)
      Process.exit(budget, :kill)
      assert_receive {:DOWN, ^ref, :process, _, :killed}

      wait_until(fn ->
        new = Process.whereis(Joseph.Sessions.Supervisor)
        new && new != supervisor && Process.whereis(CrashBudget)
      end)

      assert Process.whereis(Joseph.Sessions.Tree) == tree

      # The task giving the session up is still running, and the new
      # budget knows it.
      assert Process.alive?(stopping)
      assert Sessions.ensure_started(poisoned.id) == {:error, :crash_loop}

      # The crash before it is still counted, and the session is back.
      assert CrashBudget.info(counted.id).crashes == 1
      wait_until(fn -> GenServer.whereis(Server.via(counted.id)) end)

      Crashing.release_stop(stopping)
      wait_until(fn -> not CrashBudget.giving_up?(poisoned.id) end)
      assert {:ok, _pid} = Sessions.ensure_started(poisoned.id)
    end
  end

  describe "a restart of the session supervisor" do
    test "brings the open sessions back without anything calling them" do
      first = idle_session()
      second = idle_session()
      closed = idle_session()
      {:ok, _} = Sessions.cancel(closed.id)

      tree = Process.whereis(Joseph.Sessions.Tree)
      old = kill_supervisor()

      for session <- [first, second] do
        wait_until(fn ->
          case GenServer.whereis(Server.via(session.id)) do
            nil -> false
            pid -> pid not in old and Process.alive?(pid)
          end
        end)

        # Going down with the supervisor is not a crash of their own.
        assert %{crashes: 0, restarting: false} = CrashBudget.info(session.id)
      end

      refute GenServer.whereis(Server.via(closed.id))
      assert Process.whereis(Joseph.Sessions.Tree) == tree
    end

    test "survives a session that crashes as it is resumed" do
      healthy = idle_session()
      poisoned = poisoned_session(idle_session())

      tree = Process.whereis(Joseph.Sessions.Tree)
      kill_supervisor()
      supervisor = Process.whereis(Joseph.Sessions.Supervisor)

      wait_until(fn -> Sessions.get_session(poisoned.id).status == "failed" end)
      wait_until(fn -> GenServer.whereis(Server.via(healthy.id)) end)
      healthy_pid = GenServer.whereis(Server.via(healthy.id))

      # Nothing is left to start the failed session again: no restart is
      # due and nothing is giving it up.
      wait_until(fn -> settled?(poisoned.id) end)
      refute GenServer.whereis(Server.via(poisoned.id))

      {crashes, _seconds} = CrashBudget.limit()
      assert runs(poisoned.id) == crashes

      assert Process.whereis(Joseph.Sessions.Supervisor) == supervisor
      assert Process.whereis(Joseph.Sessions.Tree) == tree
      assert GenServer.whereis(Server.via(healthy.id)) == healthy_pid
      assert Enum.count(Sessions.list_events(poisoned.id), &(&1.type == "crash_loop")) == 1
    end
  end

  defp idle_session do
    {:ok, session} = Sessions.create_session(%{kind: "worker", name: "task"})
    {:ok, _} = Sessions.set_status(session.id, "starting")
    {:ok, session} = Sessions.set_status(session.id, "idle")
    session
  end

  # A `running` session in the crashing harness, with no process: the
  # first process that recovers it crashes, and so does each one after.
  defp poisoned_session(parent, opts \\ []) do
    {:ok, session} =
      Sessions.create_session(%{
        kind: "worker",
        name: "poisoned",
        harness: "crashing",
        parent_id: parent.id
      })

    {:ok, _} = Sessions.set_status(session.id, "starting")
    {:ok, session} = Sessions.set_status(session.id, "running")

    if body = opts[:input] do
      {:ok, _input} = Sessions.send_input(session.id, %{body: body, sender: "user"})
    end

    pid = GenServer.whereis(Server.via(session.id))
    :ok = DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)
    wait_until(fn -> Registry.lookup(Joseph.Sessions.Registry, session.id) == [] end)
    session
  end

  defp put_backoff(backoff) do
    config = Application.get_env(:joseph, CrashBudget, [])
    Application.put_env(:joseph, CrashBudget, Keyword.put(config, :backoff, backoff))
    on_exit(fn -> Application.put_env(:joseph, CrashBudget, config) end)
  end

  defp kill(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
  end

  # Returns once the new process has recovered its session. A process
  # killed while it reads the database would take the test's connection
  # with it.
  defp wait_for_new_process(session_id, old) do
    wait_until(fn ->
      case GenServer.whereis(Server.via(session_id)) do
        nil -> false
        pid -> pid != old
      end
    end)

    pid = GenServer.whereis(Server.via(session_id))
    _state = :sys.get_state(pid)
    pid
  end

  defp idle_budget, do: %{crashes: 0, restarting: false, giving_up: false}

  # No restart of the session is due and nothing is giving it up.
  defp settled?(session_id) do
    match?(%{restarting: false, giving_up: false}, CrashBudget.info(session_id))
  end

  # How many processes of the session ran its recovery.
  defp runs(session_id, count \\ 0) do
    receive do
      {:status_called, ^session_id} -> runs(session_id, count + 1)
    after
      0 -> count
    end
  end

  # Kills the session supervisor and waits for its replacement. Returns
  # the session processes that went with it.
  defp kill_supervisor do
    supervisor = Process.whereis(Joseph.Sessions.Supervisor)
    old = for {_, pid, _, _} <- DynamicSupervisor.which_children(supervisor), do: pid
    ref = Process.monitor(supervisor)
    Process.exit(supervisor, :kill)
    assert_receive {:DOWN, ^ref, :process, _, :killed}

    wait_until(fn ->
      case Process.whereis(Joseph.Sessions.Supervisor) do
        nil -> false
        pid -> pid != supervisor
      end
    end)

    old
  end

  defp status_changes(session_id) do
    for %{type: "status_changed"} = event <- Sessions.list_events(session_id), do: event
  end

  defp report(session_id, type) do
    session_id
    |> Sessions.list_inputs()
    |> Enum.map(&Jason.decode(&1.body))
    |> Enum.find_value(fn
      {:ok, %{"type" => ^type} = report} -> report
      _other -> nil
    end)
  end

  defp wait_until(fun, tries \\ 1_000) do
    unless fun.() do
      if tries == 0, do: flunk("the wait ran out")
      Process.sleep(5)
      wait_until(fun, tries - 1)
    end
  end
end
