defmodule Joseph.TaskTimesTest do
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.Sessions
  alias Joseph.Sessions.Session

  alias Joseph.Repo.Migrations.AddStartedAndEndedToSessions, as: Migration

  # `mix test` migrates first, which may have loaded the migration already.
  setup_all do
    unless Code.ensure_loaded?(Migration) do
      Code.require_file(
        "priv/repo/migrations/20261211100000_add_started_and_ended_to_sessions.exs",
        File.cwd!()
      )
    end

    :ok
  end

  defp at(session_id, to) do
    session_id
    |> Sessions.list_events()
    |> Enum.find(&(&1.type == "status_changed" and &1.payload["to"] == to))
    |> Map.fetch!(:inserted_at)
  end

  defp close_to?(a, b), do: abs(DateTime.diff(a, b, :millisecond)) < 1000

  describe "the stored start and end" do
    test "a queued session has neither" do
      session = create_session()
      assert %Session{started_at: nil, ended_at: nil} = Sessions.get_session(session.id)
      assert Session.duration(session) == nil
    end

    test "the start is written when the session leaves the queue, once" do
      session = create_session()
      {:ok, starting} = Sessions.set_status(session.id, "starting")
      assert close_to?(starting.started_at, at(session.id, "starting"))
      assert starting.ended_at == nil

      {:ok, running} = Sessions.set_status(session.id, "running")
      {:ok, idle} = Sessions.set_status(session.id, "idle")
      {:ok, again} = Sessions.set_status(session.id, "running")

      for later <- [running, idle, again] do
        assert later.started_at == starting.started_at
        assert later.ended_at == nil
      end
    end

    test "the end is written when the session completes, fails or is cancelled" do
      for to <- ~w(completed failed) do
        session = running_session()
        {:ok, ended} = Sessions.set_status(session.id, to)
        assert close_to?(ended.ended_at, at(session.id, to))
        assert ended.started_at == session.started_at
      end

      session = running_session()
      {:ok, cancelled} = Sessions.cancel(session.id)
      assert close_to?(cancelled.ended_at, at(session.id, "cancelled"))
    end

    test "a session cancelled in the queue has an end and no start" do
      session = create_session()
      {:ok, cancelled} = Sessions.cancel(session.id)

      assert cancelled.started_at == nil
      assert %DateTime{} = cancelled.ended_at
      assert Session.duration(cancelled) == nil
    end

    test "archiving changes neither" do
      session = running_session()
      {:ok, ended} = Sessions.set_status(session.id, "completed")
      {:ok, archived} = Sessions.archive(session.id)

      assert archived.status == "archived"
      assert archived.started_at == ended.started_at
      assert archived.ended_at == ended.ended_at
    end
  end

  describe "duration/2 and queued_for/1" do
    test "runs to now while the session is open and stops at its end" do
      start = ~U[2026-12-09 10:00:00.000000Z]
      open = %Session{created_at: start, started_at: start}

      assert Session.duration(open, DateTime.add(start, 90)) == 90
      # A clock that has gone back gives no time below nothing.
      assert Session.duration(open, DateTime.add(start, -5)) == 0

      ended = %{open | ended_at: DateTime.add(start, 3700)}
      assert Session.duration(ended, DateTime.add(start, 999_999)) == 3700
    end

    test "the wait in the queue is from creation to the start" do
      created = ~U[2026-12-09 10:00:00.000000Z]
      assert Session.queued_for(%Session{created_at: created}) == nil

      assert Session.queued_for(%Session{
               created_at: created,
               started_at: DateTime.add(created, 240)
             }) == 240
    end
  end

  describe "the migration's backfill" do
    # Leaves the rows as they were before the columns were there.
    defp forget(ids) do
      Repo.update_all(from(s in Session, where: s.id in ^ids),
        set: [started_at: nil, ended_at: nil]
      )
    end

    # The module is loaded when the tests run, not when they are compiled.
    defp backfill, do: Repo.query!(apply(Migration, :backfill, []))

    test "fills the times from each session's status events" do
      queued = create_session()

      cancelled_in_queue = create_session()
      {:ok, _} = Sessions.cancel(cancelled_in_queue.id)

      running = running_session()

      completed = running_session()
      {:ok, _} = Sessions.set_status(completed.id, "idle")
      {:ok, _} = Sessions.set_status(completed.id, "running")
      {:ok, _} = Sessions.set_status(completed.id, "completed")

      failed = running_session()
      {:ok, _} = Sessions.set_status(failed.id, "failed")

      archived = running_session()
      {:ok, _} = Sessions.cancel(archived.id)
      {:ok, _} = Sessions.archive(archived.id)

      all = [queued, cancelled_in_queue, running, completed, failed, archived]
      before = Map.new(all, &{&1.id, Sessions.get_session(&1.id)})
      forget(Enum.map(all, & &1.id))
      backfill()

      now = fn session -> Sessions.get_session(session.id) end

      assert %Session{started_at: nil, ended_at: nil} = now.(queued)

      assert %Session{started_at: nil, ended_at: ended} = now.(cancelled_in_queue)
      assert ended == at(cancelled_in_queue.id, "cancelled")

      assert %Session{started_at: started, ended_at: nil} = now.(running)
      assert started == at(running.id, "starting")

      assert %Session{started_at: started, ended_at: ended} = now.(completed)
      assert started == at(completed.id, "starting")
      assert ended == at(completed.id, "completed")

      assert %Session{ended_at: ended} = now.(failed)
      assert ended == at(failed.id, "failed")

      assert %Session{status: "archived", started_at: started, ended_at: ended} = now.(archived)
      assert started == at(archived.id, "starting")
      assert ended == at(archived.id, "cancelled")

      # Nothing else on a row moves, `updated_at` included.
      for session <- all do
        was = before[session.id]
        assert %Session{} = is = now.(session)
        assert is.updated_at == was.updated_at
        assert is.status == was.status
      end
    end

    test "leaves a time that is already there, and can be run twice" do
      session = running_session()
      {:ok, _} = Sessions.set_status(session.id, "completed")
      kept = Sessions.get_session(session.id)

      backfill()
      backfill()

      assert Sessions.get_session(session.id) == kept
    end

    test "a session with no events at all keeps both empty" do
      id = Ecto.UUID.generate()
      Repo.insert!(%Session{id: id, kind: "worker", status: "completed", origin: "user"})

      backfill()

      assert %Session{started_at: nil, ended_at: nil} = Repo.get!(Session, id)
    end
  end
end
