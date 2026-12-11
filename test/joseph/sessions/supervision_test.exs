defmodule Joseph.Sessions.SupervisionTest do
  # Kills and restarts the session supervisor, so nothing else may run
  # at the same time; `Joseph.DataCase` makes every database test
  # synchronous anyway.
  use Joseph.DataCase

  alias Joseph.Harness.Crashing
  alias Joseph.Sessions
  alias Joseph.Sessions.{CrashBudget, Server}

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
      assert crash.payload["reason"] =~ "the harness is poisoned"

      assert %{payload: %{"from" => "running", "to" => "failed", "reason" => "crash_loop"}} =
               List.last(status_changes(poisoned.id))

      # The session upstream is told, as for any other failure.
      wait_until(fn -> report(parent.id, "task_failed") end)
      assert report(parent.id, "task_failed")["payload"]["reason"] =~ "crash_loop"

      # Nobody else was restarted.
      assert Process.whereis(Joseph.Sessions.Supervisor) == supervisor
      assert GenServer.whereis(Server.via(sibling.id)) == sibling_pid
      assert Process.alive?(sibling_pid)

      # Failed, it recovers nothing and can be started again once the
      # budget has heard that the giving up is done.
      wait_until(fn -> match?({:ok, _pid}, Sessions.ensure_started(poisoned.id)) end)
      assert Process.alive?(GenServer.whereis(Server.via(poisoned.id)))
    end

    test "is restarted while it is within its budget" do
      session = idle_session()
      pid = GenServer.whereis(Server.via(session.id))

      Process.exit(pid, :kill)

      wait_until(fn ->
        new = GenServer.whereis(Server.via(session.id))
        new && new != pid
      end)

      assert Sessions.get_session(session.id).status == "idle"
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

      # Long enough for a loop to show.
      Process.sleep(200)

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
  defp poisoned_session(parent) do
    {:ok, session} =
      Sessions.create_session(%{
        kind: "worker",
        name: "poisoned",
        harness: "crashing",
        parent_id: parent.id
      })

    {:ok, _} = Sessions.set_status(session.id, "starting")
    {:ok, session} = Sessions.set_status(session.id, "running")

    pid = GenServer.whereis(Server.via(session.id))
    :ok = DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)
    wait_until(fn -> Registry.lookup(Joseph.Sessions.Registry, session.id) == [] end)
    session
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
