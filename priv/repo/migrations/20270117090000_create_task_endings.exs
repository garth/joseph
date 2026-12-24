defmodule Joseph.Repo.Migrations.CreateTaskEndings do
  use Ecto.Migration

  def change do
    # What is still to be done about a session that has closed: artefacts to
    # store, a report to send upstream, lost inputs to tell their senders
    # of. The row is written in the transaction that closes the session and
    # deleted once all of it is done (Joseph.Tasks.Endings).
    create table(:task_endings) do
      add :session_id, :binary_id, null: false
      add :owed, :map, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:task_endings, [:session_id])

    # To ask whether a report was sent, whatever session it was sent to
    # (Joseph.Sessions.sent?/2). The index there is begins with the session.
    create index(:inputs, [:sender, :idempotency_key])
  end
end
