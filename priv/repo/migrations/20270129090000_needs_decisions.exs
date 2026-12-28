defmodule Joseph.Repo.Migrations.NeedsDecisions do
  use Ecto.Migration

  def up do
    alter table(:needs) do
      # The head commit of a pull request, from the same answer of
      # GitHub's as its state. A row from before has none, and is listed
      # once the next look, within a minute, has brought it.
      add :head, :string
    end

    # What the user decided from a row (`Joseph.Needs.Decision`): each
    # version of a thing is decided once, and again only by an attempt that
    # knows of the ones before it.
    create table(:needs_decisions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :subject, :string, null: false
      add :version, :string, null: false
      add :attempt, :integer, null: false
      add :action, :string, null: false
      add :session_id, :binary_id, null: false
      add :input_seq, :integer, null: false
      add :lost_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:needs_decisions, [:subject, :version, :attempt])
    create index(:needs_decisions, [:session_id, :input_seq])

    flush()

    # Two of Joseph's questions could both wait for the answer of one task
    # when the earlier was about several. The later one takes its place, as
    # it would now. The tasks a question names are in its message's event.
    execute("""
    UPDATE needs SET settled_at = strftime('%Y-%m-%dT%H:%M:%f000Z', 'now'), settled_how = 'replaced'
    WHERE kind = 'question' AND waits AND settled_at IS NULL AND EXISTS (
      SELECT 1
      FROM needs AS later
      JOIN events AS asked ON asked.session_id = needs.session_id AND asked.seq = needs.seq
      JOIN events AS again ON again.session_id = later.session_id AND again.seq = later.seq
      JOIN json_each(asked.payload, '$.tasks') AS task
      JOIN json_each(again.payload, '$.tasks') AS same ON same.value = task.value
      JOIN sessions AS waiting ON waiting.id = task.value AND waiting.status = 'waiting_input'
      WHERE later.kind = 'question' AND later.waits AND later.settled_at IS NULL
        AND later.inserted_at > needs.inserted_at
    )
    """)
  end

  def down do
    drop table(:needs_decisions)

    alter table(:needs) do
      remove :head
    end
  end
end
