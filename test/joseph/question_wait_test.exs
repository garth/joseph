defmodule Joseph.QuestionWaitTest do
  @moduledoc """
  A task that asked a question (`request_input`) keeps waiting for the
  answer through a restart of its session process and through a
  permission request that closes, in every harness, and the answer begins
  a new turn.
  """

  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Harness.Fake
  alias Joseph.Sessions
  alias Joseph.Sessions.Server
  alias Joseph.Tasks

  @harnesses ["claude-code", "codex", "copilot"]

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    harnesses = Application.get_env(:joseph, :harnesses)
    Application.put_env(:joseph, :harnesses, Map.new(@harnesses, &{&1, Fake}))
    on_exit(fn -> Application.put_env(:joseph, :harnesses, harnesses) end)
    :ok
  end

  # A task in the middle of a turn, in `harness`, started by Joseph's
  # session `coordinator` (a new one by default; only one may be open).
  defp working_task(harness, coordinator \\ nil) do
    coordinator = coordinator || running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "Fix it", name: "fix", harness: harness})
    assert_receive {:harness, :start, _, "Fix it"}
    :ok = Sessions.signal(task.id, "turn_started")
    assert status(task) == "running"
    task
  end

  defp status(task), do: Sessions.get_session(task.id).status

  defp restart(task) do
    pid = GenServer.whereis(Server.via(task.id))
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    wait_for(fn -> GenServer.whereis(Server.via(task.id)) end) |> :sys.get_state()
  end

  defp wait_for(fun, attempts \\ 500) do
    case fun.() do
      empty when empty in [nil, false, []] and attempts > 0 ->
        Process.sleep(10)
        wait_for(fun, attempts - 1)

      result ->
        result
    end
  end

  for harness <- @harnesses do
    test "a question still waits for its answer after a restart (#{harness})" do
      task = working_task(unquote(harness))
      {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Which branch?")
      :ok = Sessions.signal(task.id, "turn_ended")
      assert status(task) == "waiting_input"

      restart(task)
      assert status(task) == "waiting_input"

      refute Enum.any?(
               Sessions.list_events(task.id),
               &(&1.type == "status_changed" and &1.payload["reason"] == "permission_expired")
             )
    end

    test "a question still waits after a permission request asked beside it closes (#{harness})" do
      task = working_task(unquote(harness))

      request =
        Task.async(fn -> Sessions.request_permission(task.id, %{"tool_name" => "Bash"}) end)

      [%{seq: seq}] = wait_for(fn -> Sessions.pending_permissions(task.id) end)
      assert status(task) == "waiting_input"

      {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Which branch?")
      assert :ok = Sessions.answer_permission(task.id, seq, :allow)
      assert Task.await(request) == {:ok, %{behavior: "allow"}}
      assert status(task) == "waiting_input"

      # And after a restart with the permission request left open.
      task2 = working_task(unquote(harness), Sessions.get_session(task.parent_id))
      _ = Task.async(fn -> Sessions.request_permission(task2.id, %{"tool_name" => "Bash"}) end)
      [_] = wait_for(fn -> Sessions.pending_permissions(task2.id) end)
      {:ok, _} = Tasks.request_input(Sessions.get_session(task2.id), "Which branch?")

      restart(task2)
      assert Sessions.pending_permissions(task2.id) == []
      assert status(task2) == "waiting_input"
    end
  end

  test "a session waiting only for a permission carries on when a restart expires it" do
    task = working_task("claude-code")
    _ = Task.async(fn -> Sessions.request_permission(task.id, %{"tool_name" => "Bash"}) end)
    [_] = wait_for(fn -> Sessions.pending_permissions(task.id) end)
    assert status(task) == "waiting_input"

    restart(task)
    assert status(task) == "running"
  end

  test "the answer to a question begins a new turn; a permission answered does not" do
    task = working_task("copilot")
    began = Sessions.turn_started_at(task.id)

    # A permission asked and answered in the turn is part of it.
    request = Task.async(fn -> Sessions.request_permission(task.id, %{"tool_name" => "Bash"}) end)
    [%{seq: seq}] = wait_for(fn -> Sessions.pending_permissions(task.id) end)
    Process.sleep(5)
    assert :ok = Sessions.answer_permission(task.id, seq, :allow)
    Task.await(request)
    assert status(task) == "running"
    assert Sessions.turn_started_at(task.id) == began

    # A question, then its answer: a new turn, with a time of its own.
    {:ok, _} = Tasks.request_input(Sessions.get_session(task.id), "Which branch?")
    :ok = Sessions.signal(task.id, "turn_ended")
    Process.sleep(5)
    %{seq: asked} = Sessions.open_question(Sessions.get_session(task.id))
    {:ok, _} = Sessions.send_input(task.id, %{body: "main", sender: "user", question: asked})
    assert wait_for(fn -> status(task) == "running" end)

    answered = Sessions.turn_started_at(task.id)
    assert DateTime.compare(answered, began) == :gt
  end
end
