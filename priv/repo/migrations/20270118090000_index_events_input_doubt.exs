defmodule Joseph.Repo.Migrations.IndexEventsInputDoubt do
  use Ecto.Migration

  # Joseph.Sessions.last_doubt/2 is asked at every delivery, and without this
  # it reads the whole of a session's log. Only the few events it looks for
  # are in the index. SQLite uses it as long as the query names the same types
  # in the same way.
  def up do
    execute("""
    CREATE INDEX events_input_doubt_index
    ON events (session_id, json_extract(payload, '$.input_seq'), seq)
    WHERE type IN ('input_unconfirmed', 'input_requeued')
    """)
  end

  def down, do: execute("DROP INDEX events_input_doubt_index")
end
