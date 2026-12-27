defmodule Joseph.TaskWaitTest do
  @moduledoc """
  A task that says, with `report_waiting`, that it waits for something
  that is not a person: how that reads, what ends it, and that no such
  task sleeps past the time it gave.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Needs
  alias Joseph.Sessions
  alias Joseph.Sessions.{Server, Session}
  alias Joseph.Tasks

  @reason "the first backup to finish"

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    Application.put_env(:joseph, :unreported_stop_grace, 0)
    on_exit(fn -> Application.put_env(:joseph, :unreported_stop_grace, nil) end)

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Set up the backup", name: "backup"})
    assert_receive {:harness, :start, _, "Set up the backup"}

    %{coordinator: coordinator, task: task}
  end

  defp stop(task, text \\ "Still copying."),
    do: Sessions.signal(task.id, "turn_ended", %{"last_assistant_message" => text})

  # A turn the agent starts by itself, as when a job in the background ends.
  defp wake(task), do: Sessions.signal(task.id, "turn_started", %{})

  defp events(task, type), do: for(%{type: ^type} = e <- Sessions.list_events(task.id), do: e)

  defp get(task), do: Sessions.get_session(task.id)

  defp upstream(coordinator),
    do: for(i <- Sessions.list_inputs(coordinator.id), do: Jason.decode!(i.body)["type"])

  defp later(minutes), do: DateTime.add(DateTime.utc_now(), minutes, :minute)

  defp declare(task, minutes \\ 60), do: Tasks.declare_wait(get(task), @reason, minutes)

  test "a turn that ends with a wait gets no reminder and no report, and needs nobody",
       %{coordinator: coordinator, task: task} do
    assert {:ok, %{waiting: %{reason: @reason, until: until}, note: note}} =
             Tools.call(get(task), "report_waiting", %{"reason" => @reason, "minutes" => 90})

    assert note =~ "End your turn"
    assert_in_delta DateTime.diff(until, DateTime.utc_now()), 90 * 60, 5
    assert %Session{status: "running", attention: nil} = get(task)

    :ok = stop(task)

    assert %Session{status: "idle", attention: "waiting"} = get(task)
    assert events(task, "stopped_without_report") == []
    assert [_] = events(task, "wait_started")
    assert upstream(coordinator) == []
    refute_receive {:harness, :send, _, _}, 50

    assert Needs.list() == []
    assert Sessions.list_sessions(attention: true) == []
  end

  test "list_tasks and get_task say what the task waits for and until when",
       %{coordinator: coordinator, task: task} do
    {:ok, %{until: until}} = declare(task)
    :ok = stop(task)

    assert {:ok, %{tasks: [listed]}} = Tools.call(coordinator, "list_tasks", %{})
    assert %{attention: "waiting", waiting: %{reason: @reason, until: at}} = listed
    assert DateTime.compare(at, until) == :eq

    assert {:ok, %{task: %{attention: "waiting", waiting: %{reason: @reason}}}} =
             Tools.call(coordinator, "get_task", %{"task_id" => task.id})

    {:ok, _} = Tasks.send_to_task(coordinator, task.id, "How far is it?")
    assert {:ok, %{tasks: [listed]}} = Tools.call(coordinator, "list_tasks", %{})
    refute Map.has_key?(listed, :waiting)
  end

  test "the wait holds through turns the task starts by itself", %{task: task} do
    {:ok, _} = declare(task)
    :ok = stop(task)
    :ok = wake(task)
    assert %Session{status: "running", attention: nil} = get(task)
    :ok = stop(task)

    assert %Session{status: "idle", attention: "waiting"} = get(task)
    assert events(task, "stopped_without_report") == []
  end

  test "a message ends the wait, and a stop after it is a stop like any other",
       %{coordinator: coordinator, task: task} do
    {:ok, _} = declare(task)
    :ok = stop(task)
    {:ok, _} = Tasks.send_to_task(coordinator, task.id, "How far is it?")
    assert_receive {:harness, :send, _, "How far is it?"}
    assert %Session{status: "running", attention: nil} = get(task)

    :ok = stop(task)
    nudge = Server.nudge()
    assert_receive {:harness, :send, _, ^nudge}
    assert nudge =~ "report_waiting"

    # Declared again, it waits again.
    {:ok, _} = declare(task)
    :ok = stop(task)
    assert %Session{status: "idle", attention: "waiting"} = get(task)
  end

  test "a task whose time is up is told once to look again, and a silent one is reported",
       %{coordinator: coordinator, task: task} do
    {:ok, _} = declare(task, 60)
    :ok = stop(task)

    :ok = Tasks.check_waits(later(59))
    assert %Session{status: "idle", attention: "waiting"} = get(task)

    :ok = Tasks.check_waits(later(61))
    message = Server.wait_over_message()
    assert_receive {:harness, :send, _, ^message}
    assert %Session{status: "running", attention: nil} = get(task)
    assert [_] = events(task, "wait_over")

    :ok = Tasks.check_waits(later(62))
    refute_receive {:harness, :send, _, _}, 50

    :ok = stop(task)
    nudge = Server.nudge()
    assert_receive {:harness, :send, _, ^nudge}
    :ok = stop(task)
    assert %Session{status: "idle", attention: "stopped_without_report"} = get(task)
    assert upstream(coordinator) == ["stopped_without_report"]
  end

  test "a silent stop after a new wait is reported again", %{coordinator: coordinator, task: task} do
    :ok = stop(task)
    :ok = stop(task)
    assert upstream(coordinator) == ["stopped_without_report"]

    # It says what it waits for while at rest, which takes the mark away.
    {:ok, _} = declare(task, 60)
    assert %Session{status: "idle", attention: "waiting"} = get(task)

    :ok = Tasks.check_waits(later(61))
    :ok = stop(task)
    :ok = stop(task)
    assert upstream(coordinator) == ["stopped_without_report", "stopped_without_report"]
  end

  test "a turn that ends after the time gets the usual reminder", %{task: task} do
    {:ok, _} = Tasks.declare_wait(get(task), @reason, 10, later(-20))
    :ok = stop(task)
    nudge = Server.nudge()
    assert_receive {:harness, :send, _, ^nudge}
  end

  test "an open question stays in sight: no wait is recorded over it", %{task: task} do
    {:ok, _} = Tasks.request_input(get(task), "Which disk?")

    assert {:error, message} =
             Tools.call(get(task), "report_waiting", %{"reason" => @reason, "minutes" => 60})

    assert message =~ "still open"
    :ok = stop(task)
    assert %Session{status: "waiting_input"} = get(task)
    assert events(task, "wait_declared") == []
    assert [_] = Needs.list()
  end

  test "a question asked after a wait takes its place", %{coordinator: coordinator, task: task} do
    {:ok, _} = declare(task)
    {:ok, _} = Tasks.request_input(get(task), "Which disk?")
    :ok = stop(task)
    assert %Session{status: "waiting_input"} = get(task)

    :ok = Tasks.check_waits(later(61))
    assert %Session{status: "waiting_input"} = get(task)
    assert events(task, "wait_over") == []

    {:ok, _} = Tasks.send_to_task(coordinator, task.id, "The first one")
    :ok = stop(task)
    refute get(task).attention == "waiting"
  end

  test "a wait outlives a restart of the session's process", %{task: task} do
    {:ok, _} = declare(task)
    :ok = stop(task)
    [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, task.id)
    :ok = DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)

    :ok = Tasks.check_waits(later(1))
    assert %Session{status: "idle", attention: "waiting"} = get(task)
    assert events(task, "stopped_without_report") == []

    :ok = Tasks.check_waits(later(61))
    message = Server.wait_over_message()
    assert_receive {:harness, _, _, ^message}
  end

  test "a wait that lost its mark gets it back", %{task: task} do
    {:ok, _} = declare(task)
    :ok = stop(task)
    [{pid, _}] = Registry.lookup(Joseph.Sessions.Registry, task.id)

    :sys.replace_state(pid, fn state ->
      %{state | session: Repo.update!(Ecto.Changeset.change(state.session, attention: nil))}
    end)

    :ok = Tasks.check_waits(later(1))
    assert %Session{attention: "waiting"} = get(task)
  end

  test "a finished task waits for nothing", %{task: task} do
    {:ok, _} = declare(task)
    {:ok, _} = Tasks.complete_task(get(task), %{outcome: "Done"}) |> shown(task)
    :ok = Tasks.check_waits(later(61))
    assert events(task, "wait_over") == []

    assert {:error, _} =
             Tools.call(get(task), "report_waiting", %{"reason" => "x", "minutes" => 5})
  end

  test "the reason and the minutes are checked", %{task: task} do
    for args <- [
          %{"reason" => @reason},
          %{"reason" => @reason, "minutes" => 0},
          %{"reason" => @reason, "minutes" => 1441},
          %{"reason" => @reason, "minutes" => 1.5},
          %{"reason" => @reason, "minutes" => "60"}
        ] do
      assert {:error, message} = Tools.call(get(task), "report_waiting", args)
      assert message =~ "from 1 to 1440"
    end

    for reason <- [" \n ", String.duplicate("x", 201)] do
      assert {:error, message} =
               Tools.call(get(task), "report_waiting", %{"reason" => reason, "minutes" => 5})

      assert message =~ "at most 200 characters"
    end

    assert {:ok, %{waiting: %{reason: "a b"}}} =
             Tools.call(get(task), "report_waiting", %{"reason" => " a\n b ", "minutes" => 5})
  end
end
