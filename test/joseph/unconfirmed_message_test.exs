defmodule Joseph.UnconfirmedMessageTest do
  @moduledoc """
  A message that may or may not have arrived, as Joseph is told of it and
  settles it with its tools. `Joseph.SlowTerminalTest` has the terminal's
  side.
  """
  use Joseph.DataCase

  import Joseph.SessionHelpers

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

  defp resolve(joseph, task, hold, action),
    do:
      Tools.call(joseph, "resolve_message", %{
        "task_id" => task.id,
        "hold" => hold,
        "action" => action
      })

  defp in_doubt(%{joseph: joseph, task: task}, body) do
    {:ok, %{state: "unconfirmed"}} = Tasks.send_to_task(joseph, task.id, body)
    check(task)
    [%{"hold" => hold, "body" => ^body}] = reports(joseph, "input_unconfirmed")
    hold
  end

  test "is told to Joseph once, and get_task shows it", %{joseph: joseph, task: task} = ctx do
    hold = in_doubt(ctx, "Use main")
    for _ <- 1..3, do: check(task)

    assert [_] = reports(joseph, "input_unconfirmed")
    assert {:ok, result} = Tools.call(joseph, "get_task", %{"task_id" => task.id})
    assert %{hold: ^hold, body: "Use main"} = result.unconfirmed_message
    assert result.task.attention == "message_unconfirmed"
  end

  test "goes in again, before what waits behind it, when Joseph passes that on",
       %{joseph: joseph, task: task} = ctx do
    hold = in_doubt(ctx, "Use main")
    {:ok, %{state: "queued"}} = Tasks.send_to_task(joseph, task.id, "And test it")
    Fake.unsure(false)

    assert {:ok, _} = resolve(joseph, task, hold, "send_again")
    check(task)
    assert state(task, "Use main") == "sent"
    assert state(task, "And test it") == "sent"

    # The same choice made twice does nothing the second time.
    assert {:error, message} = resolve(joseph, task, hold, "send_again")
    assert message =~ "no longer waiting for a choice"

    assert {:ok, result} = Tools.call(joseph, "get_task", %{"task_id" => task.id})
    refute Map.has_key?(result, :unconfirmed_message)
    assert result.task.attention == nil
  end

  test "is dropped, and the next one goes on, when Joseph passes that on",
       %{joseph: joseph, task: task} = ctx do
    hold = in_doubt(ctx, "Use main")
    Fake.unsure(false)
    assert {:ok, _} = resolve(joseph, task, hold, "drop")
    assert state(task, "Use main") == "dropped"
    assert {:ok, %{state: "sent"}} = Tasks.send_to_task(joseph, task.id, "And test it")
  end

  test "is settled by nothing but one of the two choices",
       %{joseph: joseph, task: task} = ctx do
    hold = in_doubt(ctx, "Use main")

    for {hold, action} <- [{to_string(hold), "drop"}, {nil, "drop"}, {hold, "press"}] do
      assert {:error, message} = resolve(joseph, task, hold, action)
      assert message =~ "hold must be a whole number"
    end

    assert {:error, _} = resolve(joseph, task, hold + 1, "drop")
    assert state(task, "Use main") == "unconfirmed"
  end

  test "is reported as in doubt when the task is cancelled",
       %{joseph: joseph, task: task} = ctx do
    in_doubt(ctx, "Use main")
    {:ok, _} = Sessions.cancel(task.id, %{sender: "user"})

    assert [%{"inputs" => [%{"body" => "Use main", "was" => "unconfirmed"}]}] =
             reports(joseph, "input_undelivered")

    assert Sessions.unconfirmed_input(task.id) == nil
  end
end
