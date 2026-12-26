defmodule Joseph.Tasks.HandoverTest do
  # The reports that a conversation of Joseph's had not read when it ended:
  # the next one is given each of them once.
  use Joseph.DataCase

  import ExUnit.CaptureLog
  import Joseph.SessionHelpers

  alias Joseph.Coordinator
  alias Joseph.Harness.Fake
  alias Joseph.Sessions
  alias Joseph.Sessions.{Input, Server}
  alias Joseph.Tasks
  alias Joseph.Tasks.{Ending, Endings}

  setup do
    stop_sessions_on_exit()
    Fake.observe()
    %{old: running_session(%{kind: "coordinator", name: "coordinator"})}
  end

  # Makes `what`, such as "INSERT ON inputs", fail until `mend/0`.
  defp break(what, condition \\ "1") do
    Repo.query!("""
    CREATE TRIGGER broken BEFORE #{what} WHEN #{condition}
    BEGIN SELECT RAISE(ABORT, 'broken by the test'); END
    """)
  end

  defp mend, do: Repo.query!("DROP TRIGGER broken")

  defp task(coordinator, name) do
    {:ok, task} = Tasks.start_task(coordinator, %{brief: "a", name: name})
    task
  end

  defp complete(task, outcome), do: {:ok, _} = Tasks.complete_task(task, %{outcome: outcome})

  # A task of its own that has completed, which `coordinator` has not read.
  defp report(coordinator, outcome), do: coordinator |> task(outcome) |> complete(outcome)

  defp end_conversation(session),
    do: {:ok, _} = Sessions.cancel(session.id, %{reason: "new conversation"})

  # A conversation that takes nothing over by itself as it is made.
  defp next_conversation, do: running_session(%{kind: "coordinator", name: "coordinator"})

  defp inputs(session), do: Sessions.list_inputs(session.id)

  defp decoded(session) do
    for %Input{body: body} <- inputs(session), {:ok, %{} = report} <- [Jason.decode(body)] do
      report
    end
  end

  defp outcomes(session) do
    for %{"type" => "task_completed", "payload" => payload} <- decoded(session),
        do: payload["outcome"]
  end

  defp of_type(session, type), do: Enum.filter(decoded(session), &(&1["type"] == type))

  defp owed do
    for %Ending{owed: owed} <- Repo.all(Ending), key <- Map.keys(owed), do: key
  end

  defp send_input(session, attrs), do: {:ok, _} = Sessions.send_input(session.id, attrs)

  describe "a report that was not read" do
    test "goes to the next conversation after a reset, in order", %{old: old} do
      for outcome <- ~w(first second third), do: report(old, outcome)
      assert outcomes(old) == ~w(first second third)

      assert {:ok, next} = Coordinator.restart()
      assert next.id != old.id
      assert outcomes(next) == ~w(first second third)
      assert owed() == []

      for report <- of_type(next, "task_completed") do
        assert %{"reported_at" => at, "may_have_been_read" => false} = report["carried_over"]
        assert {:ok, _, 0} = DateTime.from_iso8601(at)
      end
    end

    test "goes to the next conversation after a failure", %{old: old} do
      report(old, "done")
      {:ok, _} = Sessions.set_status(old.id, "failed", %{reason: "the agent stopped"})

      assert {:ok, next} = Coordinator.ensure_started()
      assert outcomes(next) == ["done"]
      assert owed() == []
    end

    test "is given once, however often it is looked for", %{old: old} do
      report(old, "done")
      {:ok, next} = Coordinator.restart()

      for _ <- 1..3, do: assert(Endings.check() == %{})
      assert :ok = Sessions.take_over_reports(next.id)
      send_input(next, %{body: "Hello", sender: "user"})
      assert outcomes(next) == ["done"]
    end

    test "goes on to a third conversation when the second did not read it either", %{old: old} do
      report(old, "done")
      end_conversation(old)
      second = next_conversation()
      Endings.check()
      [%{"carried_over" => first}] = of_type(second, "task_completed")

      end_conversation(second)
      third = next_conversation()
      Endings.check()
      assert [%{"carried_over" => ^first}] = of_type(third, "task_completed")
    end

    test "waits for a conversation through one that never took it", %{old: old} do
      report(old, "one")
      end_conversation(old)
      second = next_conversation()
      report(second, "two")
      end_conversation(second)

      third = next_conversation()
      Endings.check()
      assert outcomes(third) == ~w(one two)
      assert owed() == []
    end

    test "goes in ahead of what is sent to the next conversation", %{old: old} do
      later = task(old, "later")
      report(old, "earlier")
      end_conversation(old)

      next = next_conversation()
      complete(later, "later")
      assert outcomes(next) == ~w(earlier later)
    end

    test "is masked, as stored text is", %{old: old} do
      send_input(old, %{
        body: Jason.encode!(%{type: "note", payload: %{password: "kq8zR2m1xx"}}),
        sender: "session/#{task(old, "a").id}"
      })

      end_conversation(old)
      next = next_conversation()
      Endings.check()

      assert [_] = of_type(next, "note")
      refute Enum.any?(inputs(next), &(&1.body =~ "kq8zR2m1xx"))
    end
  end

  test "a report that was read is not given again", %{old: old} do
    report(old, "read")
    :ok = Sessions.signal(old.id, "turn_ended")
    assert [%{state: "delivered"}] = Enum.filter(inputs(old), &(&1.body =~ "task_completed"))
    report(old, "not read")

    {:ok, next} = Coordinator.restart()
    assert outcomes(next) == ["not read"]
  end

  test "a report given in the middle of a turn says that it may have been read", %{old: old} do
    end_conversation(old)
    {:ok, second} = Coordinator.ensure_started()
    :ok = Sessions.signal(second.id, "ready")
    Fake.mid_turn(true)
    send_input(second, %{body: "Hello", sender: "user"})
    report(second, "done")
    assert [%{state: "sent"}] = Enum.filter(inputs(second), &(&1.body =~ "task_completed"))

    {:ok, next} = Coordinator.restart()

    assert [%{"carried_over" => %{"may_have_been_read" => true}}] =
             of_type(next, "task_completed")
  end

  describe "a server that stops in the middle" do
    test "hands the reports over when it is back", %{old: old} do
      report(old, "done")
      end_conversation(old)
      assert owed() == ["handover"]

      # The next conversation is there, and the server stopped before it
      # was given anything.
      next = next_conversation()
      pid = GenServer.whereis(Server.via(next.id))
      :sys.get_state(pid)
      :ok = GenServer.stop(pid, :shutdown)
      assert outcomes(next) == []

      assert Endings.check() == %{}
      assert outcomes(next) == ["done"]
      assert owed() == []
    end

    test "gives all the reports of a conversation or none", %{old: old} do
      for outcome <- ~w(first second), do: report(old, outcome)
      end_conversation(old)
      next = next_conversation()
      pid = GenServer.whereis(Server.via(next.id))

      break("INSERT ON inputs", "NEW.body LIKE '%second%'")
      capture_log(fn -> Endings.check() end)
      assert outcomes(next) == []
      assert owed() == ["handover"]

      # What is sent meanwhile is taken all the same, by the same process.
      send_input(next, %{body: "Hello", sender: "user"})
      assert GenServer.whereis(Server.via(next.id)) == pid

      mend()
      Endings.check()
      assert outcomes(next) == ~w(first second)
      assert owed() == []
    end

    test "gives nothing twice when it cannot be written that it was given", %{old: old} do
      report(old, "done")
      end_conversation(old)
      next = next_conversation()

      break("DELETE ON task_endings")
      capture_log(fn -> Endings.check() end)
      assert outcomes(next) == []

      mend()
      Endings.check()
      assert outcomes(next) == ["done"]
    end
  end

  describe "what is not a report" do
    test "stays in the conversation it was sent to", %{old: old} do
      send_input(old, %{body: "Please look at the grinder", sender: "user"})

      send_input(old, %{
        body: "File these messages",
        sender: "server",
        idempotency_key: "topic_backfill:1"
      })

      {:ok, next} = Coordinator.restart()
      Endings.check()

      refute Enum.any?(inputs(next), &(&1.sender == "user" or &1.body =~ "File these"))
      assert %{state: "cancelled"} = Enum.find(inputs(old), &(&1.sender == "user"))
      assert owed() == []
    end
  end

  test "a schedule's report goes to the next conversation too", %{old: old} do
    send_input(old, %{
      body: Jason.encode!(%{type: "schedule_missed", payload: %{schedule: "backup"}}),
      sender: "schedule/backup",
      idempotency_key: "backup:1"
    })

    {:ok, next} = Coordinator.restart()
    assert [%{"payload" => %{"schedule" => "backup"}}] = of_type(next, "schedule_missed")

    assert Enum.any?(
             inputs(next),
             &(&1.sender == "schedule/backup" and &1.idempotency_key == "backup:1")
           )
  end

  describe "a question" do
    test "that is still open is told once", %{old: old} do
      asking = task(old, "asking")
      {:ok, _} = Tasks.request_input(asking, "Which branch?")
      {:ok, _} = Tasks.request_input(asking, "Which branch, and may I push?")

      {:ok, next} = Coordinator.restart()
      Endings.check()

      assert [%{"payload" => %{"question" => "Which branch, and may I push?"} = payload}] =
               of_type(next, "input_requested")

      refute Map.has_key?(payload, "replaces_open_question")
    end

    test "that was answered is not told", %{old: old} do
      asking = task(old, "asking")
      {:ok, _} = Tasks.request_input(asking, "Which branch?")
      {:ok, _} = Tasks.send_to_task(old, asking.id, "master")
      assert [_] = of_type(old, "input_requested")

      {:ok, next} = Coordinator.restart()
      assert of_type(next, "input_requested") == []
      assert owed() == []
    end
  end
end
