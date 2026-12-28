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
      add :delivered_at, :utc_datetime_usec
      add :lost_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:needs_decisions, [:subject, :version, :attempt])
    create index(:needs_decisions, [:session_id, :input_seq])

    flush()

    # An answer that is still on its way to Joseph as the server is updated.
    # It gets the decision it would have now, so that its question opens
    # again if the answer is lost. A question is settled at the time of the
    # event that queued its answer.
    execute("""
    INSERT INTO needs_decisions
      (id, subject, version, attempt, action, session_id, input_seq, inserted_at)
    SELECT
      lower(hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-4' ||
        substr(hex(randomblob(2)), 2) || '-8' || substr(hex(randomblob(2)), 2) || '-' ||
        hex(randomblob(6))),
      'question:' || needs.session_id, CAST(needs.seq AS TEXT), 0, 'answer',
      queued.session_id, inputs.seq, needs.settled_at
    FROM inputs
    CROSS JOIN events AS queued ON queued.session_id = inputs.session_id
      AND queued.type = 'input_queued'
      AND json_extract(queued.payload, '$.input_seq') = inputs.seq
    JOIN needs ON needs.settled_at = queued.inserted_at
      AND needs.seq = coalesce(json_extract(queued.payload, '$.reaction.message'),
        json_extract(queued.payload, '$.reply_to.message'))
    WHERE inputs.sender = 'user' AND inputs.state IN ('queued', 'sent', 'unconfirmed')
      AND needs.kind = 'question' AND needs.settled_how IN ('answered', 'replied')
    GROUP BY needs.id
    """)
  end

  def down do
    drop table(:needs_decisions)

    alter table(:needs) do
      remove :head
    end
  end
end
