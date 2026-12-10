defmodule Joseph.Repo.Migrations.AddStartedAndEndedToSessions do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      add :started_at, :utc_datetime_usec
      add :ended_at, :utc_datetime_usec
    end

    flush()
    execute(backfill())
  end

  def down do
    alter table(:sessions) do
      remove :started_at
      remove :ended_at
    end
  end

  @doc """
  Fills the two columns for sessions that were there before them, from
  the `status_changed` events in each one's log. A session with no such
  event keeps `NULL`: one still queued has neither, one cancelled in the
  queue has an end only, one still running has a start only. Rows that
  already have a time are left alone, so it can be run again.
  """
  def backfill do
    """
    UPDATE sessions SET
      started_at = COALESCE(started_at, (
        SELECT MIN(e.inserted_at) FROM events e
        WHERE e.session_id = sessions.id
          AND e.type = 'status_changed'
          AND json_extract(e.payload, '$.to') = 'starting'
      )),
      ended_at = COALESCE(ended_at, (
        SELECT MIN(e.inserted_at) FROM events e
        WHERE e.session_id = sessions.id
          AND e.type = 'status_changed'
          AND json_extract(e.payload, '$.to') IN ('completed', 'failed', 'cancelled')
      ))
    WHERE started_at IS NULL OR ended_at IS NULL
    """
  end
end
