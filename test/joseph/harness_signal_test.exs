defmodule Joseph.HarnessSignalTest do
  @moduledoc """
  A harness can put signals of its own into the server's terms, and can
  name its own ID for a session after launch, as Codex does.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.Sessions
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()
    Fake.observe()

    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Fix it", name: "fix"})
    assert_receive {:harness, :start, _, "Fix it"}
    :ok = Sessions.signal(task.id, "turn_started")

    %{coordinator: coordinator, task: task}
  end

  defp events(task, type) do
    for %{type: ^type} = event <- Sessions.list_events(task.id), do: event.payload
  end

  test "a signal the harness drops changes nothing", %{task: task} do
    assert :ok = Sessions.signal(task.id, "model_failed", %{"final" => false})
    assert Sessions.get_session(task.id).status == "running"
    assert events(task, "turn_failed") == []
  end

  test "a signal the harness puts in the server's terms is taken as that one",
       %{coordinator: coordinator, task: task} do
    data = %{"final" => true, "error" => "usage_limit_exceeded", "message" => "Usage limit"}
    assert :ok = Sessions.signal(task.id, "model_failed", data)

    assert Sessions.get_session(task.id).status == "idle"
    assert [_failed] = events(task, "turn_failed")

    # A usage limit is reported once the time the task waits until is known.
    Joseph.Tasks.Resets.run()

    assert [report] =
             for(input <- Sessions.list_inputs(coordinator.id), do: Jason.decode!(input.body))

    assert report["type"] == "turn_failed"
    assert report["payload"]["error"] == "usage_limit_exceeded"
  end

  defp check_agent(task) do
    pid = GenServer.whereis(Joseph.Sessions.Server.via(task.id))
    Kernel.send(pid, :check_agent)
    # A call is answered after the message above has been handled.
    Sessions.pending_permissions(task.id)
  end

  test "a signal the harness cannot settle yet is passed again while the turn lasts",
       %{task: task} do
    began = Sessions.turn_started_at(task.id)
    assert %DateTime{} = began

    assert :ok = Sessions.signal(task.id, "model_failed", %{"pending" => true})
    # The harness is told when the turn began.
    assert_receive {:harness, :signal, _, ^began}
    assert Sessions.get_session(task.id).status == "running"

    check_agent(task)
    assert_receive {:harness, :signal, _, ^began}
    assert Sessions.get_session(task.id).status == "running"

    Fake.settles(:failed)
    check_agent(task)
    assert_receive {:harness, :signal, _, ^began}
    assert Sessions.get_session(task.id).status == "idle"
    assert [_failed] = events(task, "turn_failed")

    # Settled: not passed again.
    check_agent(task)
    refute_receive {:harness, :signal, _, _}
  end

  test "a signal passed again is dropped once the turn has moved on", %{task: task} do
    assert :ok = Sessions.signal(task.id, "model_failed", %{"pending" => true})
    assert_receive {:harness, :signal, _, _}

    :ok = Sessions.signal(task.id, "turn_ended")
    Fake.settles(:failed)
    check_agent(task)
    refute_receive {:harness, :signal, _, _}
    assert events(task, "turn_failed") == []
  end

  test "the harness's own ID for the session replaces the provisional one", %{task: task} do
    assert Sessions.get_session(task.id).native_session_id == "native-" <> task.id

    :ok = Sessions.signal(task.id, "turn_ended", %{"native_session_id" => "thread-1"})
    assert Sessions.get_session(task.id).native_session_id == "thread-1"

    assert [%{"native_session_id" => "thread-1", "was" => "native-" <> _}] =
             events(task, "native_session_recorded")

    # The same ID again is not news.
    :ok = Sessions.signal(task.id, "turn_started", %{"native_session_id" => "thread-1"})
    assert [_one] = events(task, "native_session_recorded")
  end
end
