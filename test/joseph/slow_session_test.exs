defmodule Joseph.SlowSessionTest do
  @moduledoc """
  A session that is slow to answer: what is sent to it is neither lost nor
  delivered twice, and the sender carries on.
  """
  use Joseph.DataCase

  import Joseph.SessionHelpers
  import Joseph.VaultHelpers
  import ExUnit.CaptureLog

  alias Joseph.Harness.Fake
  alias Joseph.{Paths, Repo, Schedules, Sessions, Tasks}
  alias Joseph.Schedules.{Scheduler, State}
  alias Joseph.Sessions.Server

  setup :own_vault

  setup do
    stop_sessions_on_exit()
    Schedules.reload()

    on_exit(fn ->
      Application.delete_env(:joseph, Sessions)
      File.rm_rf!(Paths.get(:vault))
      Schedules.reload()
    end)

    Fake.observe()
    coordinator = running_session(%{kind: "coordinator", name: "coordinator"})
    %{coordinator: coordinator}
  end

  # Holds the session's process still, as a slow disk does, until `resume/1`.
  defp suspend(session) do
    pid = GenServer.whereis(Server.via(session.id))
    :sys.suspend(pid)
    short_wait()
    pid
  end

  # Only while a session is held still: a busy machine can take this long
  # over a call that is answered.
  defp short_wait, do: Application.put_env(:joseph, Sessions, call_timeout: 100)

  defp resume(pid) do
    Application.delete_env(:joseph, Sessions)
    :sys.resume(pid)
    :sys.get_state(pid)
  end

  defp bodies(session), do: for(input <- Sessions.list_inputs(session.id), do: input.body)

  describe "send_input/2" do
    test "says so when the session does not answer, and a repeat with the key is queued once" do
      task = running_session()
      message = %{body: "Hello", sender: "user", idempotency_key: "one"}

      pid = suspend(task)
      assert Sessions.send_input(task.id, message) == {:error, :unanswered}
      assert Sessions.send_input(task.id, message) == {:error, :unanswered}
      assert bodies(task) == []

      # Both calls were waiting, and the session takes them now.
      resume(pid)
      assert {:ok, input} = Sessions.send_input(task.id, message)
      assert bodies(task) == ["Hello"]
      assert [%{seq: seq}] = Sessions.list_inputs(task.id)
      assert input.seq == seq
    end

    test "gives the input when it was queued and only its delivery is slow", %{
      coordinator: joseph
    } do
      {:ok, task} = Tasks.start_task(joseph, %{brief: "The brief", name: "work"})
      :ok = Sessions.signal(task.id, "turn_ended")
      Fake.slow_send(400)
      short_wait()

      message = %{body: "Hello", sender: "user", idempotency_key: "one"}
      assert {:ok, %{body: "Hello"}} = Sessions.send_input(task.id, message)
      assert {:ok, %{body: "Hello"}} = Sessions.send_input(task.id, message)

      :sys.get_state(GenServer.whereis(Server.via(task.id)))
      id = task.id
      assert_received {:harness, :send, ^id, _}
      refute_received {:harness, :send, ^id, _}
      assert bodies(task) == ["The brief", "Hello"]
    end

    test "without a key it cannot be looked up" do
      task = running_session()
      suspend(task)

      assert Sessions.send_input(task.id, %{body: "Hello", sender: "user"}) ==
               {:error, :unanswered}
    end

    test "gives no answer, and does not raise, when the database fails too" do
      task = running_session()
      message = %{body: "Hello", sender: "user", idempotency_key: "one"}
      pid = suspend(task)
      Repo.query!("ALTER TABLE inputs RENAME TO inputs_away")

      log =
        capture_log(fn ->
          assert Sessions.send_input(task.id, message) == {:error, :unanswered}
        end)

      assert log =~ "could not be looked up"

      Repo.query!("ALTER TABLE inputs_away RENAME TO inputs")
      resume(pid)
      assert {:ok, _} = Sessions.send_input(task.id, message)
      assert bodies(task) == ["Hello"]
    end
  end

  test "Joseph is told that a message to a slow task may still arrive", %{coordinator: joseph} do
    task = running_session(%{parent_id: joseph.id})
    pid = suspend(task)

    assert {:error, :unanswered} =
             Tasks.send_to_task(joseph, task.id, "More", %{idempotency_key: "k"})

    resume(pid)
    assert {:ok, _} = Tasks.send_to_task(joseph, task.id, "More", %{idempotency_key: "k"})
    assert bodies(task) == ["More"]
  end

  describe "a schedule" do
    @every ~s(when: "0 21 * * *"\ntz: America/Toronto)

    defp write(id, front_matter) do
      {:ok, _} = Schedules.write(id, "---\n#{front_matter}\n---\nDo the thing.\n")
    end

    test "for a slow session fires again, and its text is queued once", %{coordinator: joseph} do
      write("evening", @every <> "\naction: send-to-session\nsession: coordinator")
      Scheduler.run(~U[2027-03-12 17:00:00Z])
      due = Repo.get(State, "evening").next_run_at

      pid = suspend(joseph)

      log =
        capture_log(fn -> assert Scheduler.run(~U[2027-03-13 02:00:00Z]) == [] end)

      assert log =~ "got no answer"
      assert Repo.get(State, "evening").next_run_at == due

      resume(pid)
      assert Scheduler.run(~U[2027-03-13 02:00:01Z]) == [{"evening", "sent"}]
      assert [body] = bodies(joseph)
      assert body =~ "schedule_fired"
      assert DateTime.after?(Repo.get(State, "evening").next_run_at, due)
    end

    @in_named @every <> "\noverlap: parallel\nworkspace: { type: named, name: notes }"

    test "that starts a task goes on when Joseph's session is slow to log it", %{
      coordinator: joseph
    } do
      write("evening", @every)
      Scheduler.run(~U[2027-03-12 17:00:00Z])
      pid = suspend(joseph)

      assert Scheduler.run(~U[2027-03-13 02:00:00Z]) == [{"evening", "started"}]
      assert Scheduler.run(~U[2027-03-13 02:00:01Z]) == []
      assert [_one] = Tasks.list_tasks()

      resume(pid)
      assert "schedule_fired" in Enum.map(Sessions.list_events(joseph.id), & &1.type)
    end

    test "whose brief a slow task gives no answer to fires once, and Joseph is told", %{
      coordinator: joseph
    } do
      {:ok, task} =
        Tasks.start_task(joseph, %{
          brief: "The brief",
          name: "by-hand",
          workspace: %{type: "named", name: "notes"}
        })

      write("evening", @in_named)
      Scheduler.run(~U[2027-03-12 17:00:00Z])
      pid = suspend(task)

      log =
        capture_log(fn ->
          assert Scheduler.run(~U[2027-03-13 02:00:00Z]) == [{"evening", "failed"}]
          assert Scheduler.run(~U[2027-03-13 02:00:01Z]) == []
        end)

      assert log =~ "not known whether the task was started"
      assert [report] = bodies(joseph)
      assert report =~ "schedule_failed"

      # The brief was tried three times under one key.
      resume(pid)
      assert bodies(task) == ["The brief", "Do the thing."]
    end

    # Takes the five seconds of a call to the list of schedules.
    test "is not lost with the scheduler when a call of the tick goes unanswered" do
      :sys.suspend(Schedules.Store)
      on_exit(fn -> :sys.resume(Schedules.Store) end)

      log =
        capture_log(fn -> assert {:noreply, 60_000} = Scheduler.handle_info(:tick, 60_000) end)

      :sys.resume(Schedules.Store)
      assert log =~ "The scheduler failed: a call to GenServer.call/3 timed out"
    end
  end
end
