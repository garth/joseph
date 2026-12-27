defmodule Joseph.UnconfirmedMessageTest do
  @moduledoc """
  A message that may or may not have arrived, as Joseph is told of it.
  `Joseph.SlowTerminalTest` has the terminal's
  side.
  """
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.MCP.Tools
  alias Joseph.Sessions
  alias Joseph.Sessions.Server
  alias Joseph.Tasks

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    Application.put_env(:joseph, :unconfirmed_grace, 0)
    on_exit(fn -> Application.delete_env(:joseph, :unconfirmed_grace) end)

    joseph = running_session(%{kind: "coordinator", name: "coordinator"})
    {:ok, task} = Tasks.start_task(joseph, %{brief: "Fix the login", name: "fix-login"})
    Fake.mid_turn(true)
    Fake.unsure(true)
    %{joseph: joseph, task: task}
  end

  defp check(task) do
    pid = GenServer.whereis(Server.via(task.id))
    send(pid, :check_agent)
    :sys.get_state(pid)
  end

  defp reports(joseph, type) do
    for input <- Sessions.list_inputs(joseph.id),
        {:ok, %{"type" => ^type} = report} <- [Jason.decode(input.body)],
        do: report["payload"]
  end

  defp state(task, body),
    do: Enum.find(Sessions.list_inputs(task.id), &(&1.body == body)).state

  defp in_doubt(%{joseph: joseph, task: task}, body) do
    {:ok, %{state: "unconfirmed"}} = Tasks.send_to_task(joseph, task.id, body)
    check(task)
  end

  test "is told to Joseph once, which has no tool to settle it",
       %{joseph: joseph, task: task} = ctx do
    in_doubt(ctx, "Use main")
    for _ <- 1..3, do: check(task)

    assert [%{"body" => "Use main"}] = reports(joseph, "input_unconfirmed")
    assert {:ok, result} = Tools.call(joseph, "get_task", %{"task_id" => task.id})
    assert result.task.attention == "message_unconfirmed"

    {_input, hold} = Sessions.unconfirmed_input(task.id)
    args = %{"task_id" => task.id, "hold" => hold, "action" => "drop"}
    assert :unknown_tool = Tools.call(joseph, "resolve_message", args)
    assert state(task, "Use main") == "unconfirmed"

    [_, about] = String.split(Coordinator.instructions(), "An input_unconfirmed report means")
    [about, _] = String.split(about, "An input_waiting report means")
    assert about =~ "on the task's page"
  end

  test "is checked for an empty prompt when it is sent again, and no other is",
       %{joseph: joseph, task: task} = ctx do
    in_doubt(ctx, "Use main")
    {:ok, %{state: "queued"}} = Tasks.send_to_task(joseph, task.id, "And test it")
    Fake.unsure(false)
    {_input, hold} = Sessions.unconfirmed_input(task.id)

    {:ok, %{state: "sent"}} = Sessions.resolve_input(task.id, hold, "send_again")
    id = task.id
    assert_received {:harness, :interject, ^id, "Use main"}
    assert_received {:harness, :send_checked, ^id, "Use main"}
    assert_received {:harness, :interject, ^id, "And test it"}
    refute_received {:harness, :send_checked, ^id, _body}
  end

  test "is reported as in doubt when the task is cancelled",
       %{joseph: joseph, task: task} = ctx do
    in_doubt(ctx, "Use main")
    {:ok, _} = Sessions.cancel(task.id, %{sender: "user"})

    assert [%{"inputs" => [%{"body" => "Use main", "was" => "unconfirmed"}]}] =
             reports(joseph, "input_undelivered")

    assert Sessions.unconfirmed_input(task.id) == nil
  end

  # Every delivery asks for it, in a log that can hold hundreds of
  # thousands of events.
  test "whether a message was sent again is looked up in an index, not by reading the log",
       %{task: task} do
    handler = "last-doubt-#{task.id}"
    test = self()

    tell = fn _event, _times, query, _config ->
      if self() == test, do: send(test, {:asked, query.query, query.params})
    end

    :telemetry.attach(handler, [:joseph, :repo, :query], tell, nil)
    assert Sessions.last_doubt(task.id, 1) == nil
    :telemetry.detach(handler)

    assert_received {:asked, query, params}
    %{rows: rows} = Repo.query!("EXPLAIN QUERY PLAN " <> query, params)
    plan = rows |> List.flatten() |> Enum.filter(&is_binary/1) |> Enum.join(" ")
    assert plan =~ "USING INDEX events_input_doubt_index (session_id=? AND <expr>=?)"
    refute plan =~ "SCAN"
    refute plan =~ "TEMP B-TREE"
  end
end
