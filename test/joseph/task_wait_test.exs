defmodule Joseph.TaskWaitTest do
  @moduledoc """
  A task that says, with `report_waiting`, that it waits for something
  that is not a person: how that reads, what ends it, and that no such
  task sleeps past the time it gave.
  """

  use Joseph.DataCase

  import Ecto.Query
  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Messages
  alias Joseph.Needs
  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Server, Session}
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

  defp requested(task) do
    with nil <- List.last(events(task, "permission_requested")) do
      Process.sleep(5)
      requested(task)
    end
  end

  # What such a turn wrote last may be a question, so it is a stop like any
  # other until the task says again that it waits.
  test "a turn the task starts by itself ends the wait, so what it writes is not hidden",
       %{coordinator: coordinator, task: task} do
    {:ok, _} = declare(task)
    :ok = stop(task)
    :ok = wake(task)
    assert %Session{status: "running", attention: nil} = get(task)
    :ok = stop(task, "The copy failed. Shall I use the other disk?")

    nudge = Server.nudge()
    assert_receive {:harness, :send, _, ^nudge}
    {:ok, _} = declare(task)
    :ok = stop(task)
    assert %Session{status: "idle", attention: "waiting"} = get(task)
    assert upstream(coordinator) == []

    :ok = wake(task)
    :ok = stop(task, "Shall I use the other disk?")
    assert_receive {:harness, :send, _, ^nudge}
    :ok = stop(task, "Shall I use the other disk?")
    assert %Session{attention: "stopped_without_report"} = get(task)
    assert upstream(coordinator) == ["stopped_without_report"]
    assert [_] = Needs.list()
  end

  test "a permission request in the turn does not end the wait it declared", %{task: task} do
    {:ok, _} = declare(task)

    # A request takes the task to `waiting_input` and back.
    asked =
      Elixir.Task.async(fn -> Sessions.request_permission(task.id, %{tool_name: "Bash"}) end)

    %{seq: seq} = requested(task)
    :ok = Sessions.answer_permission(task.id, seq, :allow)
    Elixir.Task.await(asked)
    assert %Session{status: "running"} = get(task)

    :ok = stop(task)
    assert %Session{status: "idle", attention: "waiting"} = get(task)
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

    :ok = wake(task)
    {:ok, _} = declare(task, 60)
    :ok = stop(task)
    assert %Session{status: "idle", attention: "waiting"} = get(task)

    :ok = Tasks.check_waits(later(61))
    :ok = stop(task)
    :ok = stop(task)
    assert upstream(coordinator) == ["stopped_without_report", "stopped_without_report"]
  end

  test "a job in the background cannot put a wait over a stop or a failure", %{task: task} do
    args = %{"reason" => @reason, "minutes" => 60}
    :ok = stop(task)
    :ok = stop(task)

    assert {:error, message} = Tools.call(get(task), "report_waiting", args)
    assert message =~ "has already stopped"
    assert %Session{attention: "stopped_without_report"} = get(task)

    :ok = wake(task)
    :ok = Sessions.signal(task.id, "turn_failed", %{"error" => "server_error"})
    assert {:error, _} = Tools.call(get(task), "report_waiting", args)
    assert %Session{status: "idle", attention: "turn_failed"} = get(task)
    assert events(task, "wait_declared") == []
    assert [_] = Needs.list()
  end

  test "nor in the moments before the reminder, but it can renew a wait", %{task: task} do
    Application.put_env(:joseph, :unreported_stop_grace, nil)
    args = %{"reason" => "the second copy", "minutes" => 60}
    :ok = stop(task, "Shall I use the other disk?")
    assert %Session{status: "idle", attention: nil} = get(task)
    assert {:error, _} = Tools.call(get(task), "report_waiting", args)

    :ok = wake(task)
    {:ok, _} = declare(task)
    :ok = stop(task)
    assert {:ok, _} = Tools.call(get(task), "report_waiting", args)
    assert %{reason: "the second copy"} = Sessions.waits([get(task)])[task.id]
  end

  test "a turn that ends after the time it gave has the task look again at once", %{task: task} do
    {:ok, _} = Tasks.declare_wait(get(task), @reason, 10, later(-20))
    :ok = stop(task)
    message = Server.wait_over_message()
    assert_receive {:harness, :send, _, ^message}
    assert [_] = events(task, "wait_over")
  end

  test "so has one that also waits for a peer, whatever the limit on that wait",
       %{coordinator: coordinator, task: task} do
    File.mkdir_p!(Joseph.Paths.get(:config))
    on_exit(fn -> File.rm(Joseph.Policy.path()) end)

    for limit <- ["30m", "0"] do
      File.write!(Joseph.Policy.path(), "---\nlimits:\n  peer_reply_wait: #{limit}\n---\n")
      {:ok, peer} = Tasks.start_task(coordinator, %{brief: "Help", name: "peer-#{limit}"})
      {:ok, _} = Messages.link(coordinator, task.id, peer.id, "review")
      # The word of the link starts a turn of its own.
      :ok = stop(task)
      assert %Session{status: "running"} = get(task)
      {:ok, _} = Tasks.declare_wait(get(task), @reason, 10, later(-20))
      question = %{to: peer.id, body: "Is it right?", expects_reply: true}
      {:ok, _} = Messages.send_message(get(task), question)

      :ok = stop(task)
      message = Server.wait_over_message()
      assert_receive {:harness, :send, _, ^message}
      assert %Session{status: "running", attention: nil} = get(task)
    end
  end

  describe "a task that goes on waiting" do
    # Moves everything in the task's log back by `minutes`.
    defp ago(task, minutes) do
      for e <- Sessions.list_events(task.id) do
        at = DateTime.add(e.inserted_at, -minutes, :minute)
        event = from(x in Event, where: x.session_id == ^task.id and x.seq == ^e.seq)
        Repo.update_all(event, set: [inserted_at: at])
      end
    end

    defp still_waiting(coordinator) do
      for i <- Sessions.list_inputs(coordinator.id),
          %{"type" => "task_still_waiting"} = report <- [Jason.decode!(i.body)],
          do: Map.put(report["payload"], "task", report["task"])
    end

    defp renew(task, minutes) do
      :ok = wake(task)
      {:ok, _} = declare(task, 1440)
      :ok = stop(task)
      ago(task, minutes)
    end

    test "is reported once for each day it has waited, however often it says so",
         %{coordinator: coordinator, task: task} do
      {:ok, _} = declare(task, 1440)
      :ok = stop(task)
      ago(task, 700)
      :ok = Tasks.check_waits()
      renew(task, 700)
      :ok = Tasks.check_waits()
      assert still_waiting(coordinator) == []

      renew(task, 60)
      :ok = Tasks.check_waits()
      :ok = Tasks.check_waits()

      assert [%{"hours" => 24, "reason" => @reason, "until" => _, "task" => %{"id" => id}}] =
               still_waiting(coordinator)

      assert id == task.id
      # It goes on waiting, and is nobody's to look at.
      assert %Session{status: "idle", attention: "waiting"} = get(task)
      assert Needs.list() == []

      # The next day counts from the report.
      ago(task, 1430)
      :ok = Tasks.check_waits()
      assert [_] = still_waiting(coordinator)
      renew(task, 20)
      :ok = Tasks.check_waits()
      assert [_, _] = still_waiting(coordinator)
    end

    test "is not reported for the time it worked in between",
         %{coordinator: coordinator, task: task} do
      {:ok, _} = declare(task, 60)
      :ok = stop(task)
      ago(task, 60)
      :ok = wake(task)
      ago(task, 3000)
      {:ok, _} = declare(task, 60)
      :ok = stop(task)
      :ok = Tasks.check_waits(later(30))
      assert still_waiting(coordinator) == []
    end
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

    %{seq: asked} = Sessions.open_question(get(task))
    {:ok, _} = Tasks.send_to_task(coordinator, task.id, "The first one", %{question: asked})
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
