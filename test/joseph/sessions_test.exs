defmodule Joseph.SessionsTest do
  use Joseph.DataCase

  alias Joseph.Sessions
  alias Joseph.Sessions.{Event, Input, Server, Session}

  setup do
    # Runs before the sandbox owner stops, so no session process outlives
    # its database connection.
    on_exit(&stop_servers/0)
    :ok
  end

  defp stop_servers do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Joseph.Sessions.Supervisor) do
      DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)
    end
  end

  defp create_session(attrs \\ %{}) do
    {:ok, session} = Sessions.create_session(Map.merge(%{kind: "worker", name: "task"}, attrs))
    session
  end

  defp idle_session do
    session = create_session()
    {:ok, _} = Sessions.set_status(session.id, "starting")
    {:ok, session} = Sessions.set_status(session.id, "idle")
    session
  end

  defp types(session_id), do: session_id |> Sessions.list_events() |> Enum.map(& &1.type)

  describe "create_session/1" do
    test "creates a queued session with its first event" do
      session = create_session(%{harness: "claude-code"})

      assert session.status == "queued"
      assert session.origin == "user"

      assert [%Event{seq: 1, type: "session_created", sender: "user", payload: payload}] =
               Sessions.list_events(session.id)

      assert payload["kind"] == "worker"
      assert payload["harness"] == "claude-code"
    end

    test "rejects an unknown kind" do
      assert {:error, changeset} = Sessions.create_session(%{kind: "boss"})
      assert %{kind: ["is invalid"]} = errors_on(changeset)
    end
  end

  describe "list_sessions/1" do
    test "leaves archived sessions out by default" do
      kept = create_session()
      archived = create_session()
      {:ok, _} = Sessions.cancel(archived.id)
      {:ok, _} = Sessions.archive(archived.id)

      assert Enum.map(Sessions.list_sessions(), & &1.id) == [kept.id]
      assert length(Sessions.list_sessions(include_archived: true)) == 2
    end

    test "takes one page of the list, newest first, and counts the whole of it" do
      ids = for _ <- 1..5, do: create_session().id
      newest_first = Enum.reverse(ids)

      page = fn opts -> opts |> Sessions.list_sessions() |> Enum.map(& &1.id) end

      assert page.(order: :newest, limit: 2) == Enum.take(newest_first, 2)
      assert page.(order: :newest, limit: 2, offset: 2) == Enum.slice(newest_first, 2, 2)
      assert page.(order: :newest, limit: 2, offset: 4) == Enum.drop(newest_first, 4)
      assert page.(limit: 2) == Enum.take(ids, 2)

      assert Sessions.count_sessions() == 5
      assert Sessions.count_sessions(kinds: ["coordinator"]) == 0
    end

    test "attention: true keeps the sessions that wait for someone" do
      _quiet = create_session()
      waiting = create_session()

      for status <- ~w(starting running waiting_input),
          do: {:ok, _} = Sessions.set_status(waiting.id, status)

      assert [%{id: id}] = Sessions.list_sessions(attention: true)
      assert id == waiting.id
      assert Sessions.count_sessions(attention: true) == 1
    end
  end

  describe "events" do
    test "are numbered in order and broadcast to subscribers" do
      session = create_session()
      {:ok, replay} = Sessions.subscribe(session.id)
      assert Enum.map(replay, & &1.seq) == [1]

      {:ok, event} =
        Sessions.append_event(session.id, %{
          type: "message",
          sender: "session/abc",
          payload: %{text: "hello"}
        })

      assert event.seq == 2
      assert event.payload == %{"text" => "hello"}
      assert_receive {:session_event, ^event}
    end

    test "replay from the last sequence number a client saw" do
      session = create_session()

      for n <- 1..3 do
        {:ok, _} = Sessions.append_event(session.id, %{type: "message", payload: %{n: n}})
      end

      {:ok, replay} = Sessions.subscribe(session.id, 2)
      assert Enum.map(replay, & &1.seq) == [3, 4]
      assert length(Sessions.list_events(session.id, limit: 2)) == 2
    end

    test "need a type" do
      session = create_session()
      assert {:error, changeset} = Sessions.append_event(session.id, %{payload: %{}})
      assert %{type: ["can't be blank"]} = errors_on(changeset)
    end

    test "cannot be appended to a session that does not exist" do
      assert {:error, :not_found} =
               Sessions.append_event(Ecto.UUID.generate(), %{type: "message"})
    end
  end

  describe "set_status/3" do
    test "records the change with its reason" do
      session = create_session()
      {:ok, session} = Sessions.set_status(session.id, "starting", %{reason: "policy"})

      assert session.status == "starting"
      assert Sessions.get_session(session.id).status == "starting"

      assert %Event{type: "status_changed", payload: payload} =
               List.last(Sessions.list_events(session.id))

      assert payload == %{
               "from" => "queued",
               "to" => "starting",
               "reason" => "policy",
               "idempotency_key" => nil
             }
    end

    test "refuses a transition that is not allowed" do
      session = create_session()

      assert {:error, {:invalid_transition, "queued", "completed"}} =
               Sessions.set_status(session.id, "completed")
    end

    test "writes nothing when the status is unchanged" do
      session = idle_session()
      before = types(session.id)

      assert {:ok, %Session{status: "idle"}} = Sessions.set_status(session.id, "idle")
      assert types(session.id) == before
    end
  end

  describe "send_input/2" do
    test "holds input until the session is ready for it" do
      session = create_session()
      {:ok, input} = Sessions.send_input(session.id, %{body: "go", sender: "user"})

      assert %Input{seq: 1, state: "queued"} = input
      assert Sessions.get_session(session.id).status == "queued"

      {:ok, _} = Sessions.set_status(session.id, "starting")
      {:ok, _} = Sessions.set_status(session.id, "idle")

      assert [%Input{state: "delivered"}] = Sessions.list_inputs(session.id)
      assert Sessions.get_session(session.id).status == "running"
    end

    test "delivers one input per turn, in order" do
      session = idle_session()
      {:ok, _} = Sessions.subscribe(session.id, 1_000)

      {:ok, _} =
        Sessions.send_input(session.id, %{body: "first", sender: "user", device: "phone"})

      {:ok, _} = Sessions.send_input(session.id, %{body: "second", sender: "session/abc"})

      assert [%Input{state: "delivered"}, %Input{state: "queued"}] =
               Sessions.list_inputs(session.id)

      assert_receive {:session_event, %Event{type: "input_queued", device: "phone"}}

      assert_receive {:session_event,
                      %Event{type: "input_delivered", payload: %{"body" => "first"}}}

      refute_receive {:session_event, %Event{type: "input_delivered"}}, 20

      {:ok, _} = Sessions.set_status(session.id, "idle")

      assert_receive {:session_event,
                      %Event{type: "input_delivered", payload: %{"body" => "second"}}}

      assert Sessions.list_inputs(session.id, state: "queued") == []
      assert Sessions.get_session(session.id).status == "running"
    end

    test "returns the first input when the idempotency key is repeated" do
      session = create_session()
      attrs = %{body: "go", sender: "user", idempotency_key: "k1"}

      {:ok, first} = Sessions.send_input(session.id, attrs)
      {:ok, second} = Sessions.send_input(session.id, attrs)

      assert second.seq == first.seq
      assert length(Sessions.list_inputs(session.id)) == 1
      assert Enum.count(types(session.id), &(&1 == "input_queued")) == 1
    end

    test "needs a body and a sender" do
      session = create_session()
      assert {:error, changeset} = Sessions.send_input(session.id, %{})
      assert %{body: ["can't be blank"], sender: ["can't be blank"]} = errors_on(changeset)
    end

    test "is refused by a closed session" do
      session = create_session()
      {:ok, _} = Sessions.cancel(session.id)

      assert {:error, {:not_accepting_input, "cancelled"}} =
               Sessions.send_input(session.id, %{body: "go", sender: "user"})
    end
  end

  describe "cancel_input/3" do
    test "cancels a queued input once" do
      session = create_session()
      {:ok, input} = Sessions.send_input(session.id, %{body: "go", sender: "user"})

      assert {:ok, %Input{state: "cancelled"}} = Sessions.cancel_input(session.id, input.seq)
      assert {:ok, %Input{state: "cancelled"}} = Sessions.cancel_input(session.id, input.seq)
      assert Enum.count(types(session.id), &(&1 == "input_cancelled")) == 1
    end

    test "cannot cancel a delivered or unknown input" do
      session = idle_session()
      {:ok, input} = Sessions.send_input(session.id, %{body: "go", sender: "user"})

      assert {:error, :already_delivered} = Sessions.cancel_input(session.id, input.seq)
      assert {:error, :not_found} = Sessions.cancel_input(session.id, 99)
    end
  end

  describe "cancel/2 and archive/2" do
    test "cancelling also cancels the queued inputs, and a retry changes nothing" do
      session = create_session()
      {:ok, _} = Sessions.send_input(session.id, %{body: "go", sender: "user"})

      meta = %{sender: "user", device: "laptop", idempotency_key: "c1"}
      assert {:ok, %Session{status: "cancelled"}} = Sessions.cancel(session.id, meta)
      assert [%Input{state: "cancelled"}] = Sessions.list_inputs(session.id)

      before = types(session.id)
      assert {:ok, %Session{status: "cancelled"}} = Sessions.cancel(session.id, meta)
      assert types(session.id) == before

      assert %Event{sender: "user", device: "laptop", payload: %{"idempotency_key" => "c1"}} =
               List.last(Sessions.list_events(session.id))
    end

    test "a session whose agent cannot be stopped is not cancelled, and says so" do
      Joseph.Harness.Fake.observe()
      session = create_session(%{harness: "claude-code"})
      Joseph.Harness.Fake.fail([:stop])

      assert {:error, {:harness_not_stopped, :fake_failure}} = Sessions.cancel(session.id)
      assert Sessions.get_session(session.id).status == "queued"
      assert "harness_stop_failed" in types(session.id)

      # The next try that stops it cancels the session.
      Joseph.Harness.Fake.fail([])
      assert {:ok, %Session{status: "cancelled"}} = Sessions.cancel(session.id)
      assert List.last(types(session.id)) == "status_changed"
    end

    test "a completed session cannot be cancelled" do
      session = idle_session()
      {:ok, _} = Sessions.set_status(session.id, "completed")

      assert {:error, {:invalid_transition, "completed", "cancelled"}} =
               Sessions.cancel(session.id)
    end

    test "only a closed session can be archived" do
      session = idle_session()
      assert {:error, {:invalid_transition, "idle", "archived"}} = Sessions.archive(session.id)

      {:ok, _} = Sessions.set_status(session.id, "completed")

      assert {:ok, %Session{status: "archived", archived_at: %DateTime{}}} =
               Sessions.archive(session.id)

      assert {:ok, %Session{status: "archived"}} = Sessions.archive(session.id)
      assert Enum.count(types(session.id), &(&1 == "status_changed")) == 4
    end

    test "unarchiving puts a session back to the status it was archived from" do
      session = idle_session()
      {:ok, failed} = Sessions.set_status(session.id, "failed")
      {:ok, _} = Sessions.archive(session.id)

      meta = %{sender: "user", device: "laptop", idempotency_key: "u1"}

      assert {:ok, %Session{status: "failed", archived_at: nil} = back} =
               Sessions.unarchive(session.id, meta)

      assert back.ended_at == failed.ended_at

      assert %Event{
               type: "status_changed",
               sender: "user",
               payload: %{"from" => "archived", "to" => "failed", "idempotency_key" => "u1"}
             } = List.last(Sessions.list_events(session.id))

      # Again changes nothing, and the session can be archived once more.
      before = types(session.id)
      assert {:ok, %Session{status: "failed"}} = Sessions.unarchive(session.id)
      assert types(session.id) == before
      assert {:ok, %Session{status: "archived"}} = Sessions.archive(session.id)

      cancelled = create_session()
      {:ok, _} = Sessions.cancel(cancelled.id)
      {:ok, _} = Sessions.archive(cancelled.id)
      assert {:ok, %Session{status: "cancelled"}} = Sessions.unarchive(cancelled.id)
    end

    test "only an archived or finished session can be unarchived" do
      session = idle_session()

      assert {:error, {:invalid_transition, "idle", "unarchived"}} =
               Sessions.unarchive(session.id)

      # Nor can an unarchived session be sent back to work through set_status.
      {:ok, _} = Sessions.set_status(session.id, "completed")
      {:ok, _} = Sessions.archive(session.id)
      {:ok, _} = Sessions.unarchive(session.id)

      assert {:error, {:invalid_transition, "completed", "running"}} =
               Sessions.set_status(session.id, "running")
    end

    test "cancel and archive are not reachable through set_status" do
      session = create_session()

      assert {:error, {:invalid_transition, "queued", "cancelled"}} =
               Sessions.set_status(session.id, "cancelled")
    end
  end

  describe "restart" do
    test "a restarted process continues the numbering and the queue" do
      session = create_session()
      {:ok, _} = Sessions.set_status(session.id, "starting")
      {:ok, _} = Sessions.set_status(session.id, "idle")
      {:ok, _} = Sessions.send_input(session.id, %{body: "first", sender: "user"})
      {:ok, _} = Sessions.send_input(session.id, %{body: "second", sender: "user"})
      last_seq = List.last(Sessions.list_events(session.id)).seq

      pid = GenServer.whereis(Server.via(session.id))
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      {:ok, event} = Sessions.append_event(session.id, %{type: "message"})
      assert event.seq == last_seq + 1
      assert GenServer.whereis(Server.via(session.id)) != pid

      {:ok, third} = Sessions.send_input(session.id, %{body: "third", sender: "user"})
      assert third.seq == 3

      {:ok, _} = Sessions.set_status(session.id, "idle")

      assert [%Input{state: "delivered"}, %Input{state: "delivered"}, %Input{state: "queued"}] =
               Sessions.list_inputs(session.id)
    end

    test "resume_active/0 starts the processes of open sessions only" do
      open = create_session()
      closed = create_session()
      {:ok, _} = Sessions.cancel(closed.id)
      stop_servers()

      Sessions.resume_active()

      assert GenServer.whereis(Server.via(open.id))
      refute GenServer.whereis(Server.via(closed.id))
    end
  end
end
