defmodule Joseph.Repo.Migrations.SessionsConversation do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      # The number of a conversation with Joseph, a session of kind
      # `coordinator`: 1 for the first and one more for each after it,
      # given when the session is created. Other sessions have none.
      add :conversation, :integer
    end

    # The conversations so far, in the order they began.
    execute """
    UPDATE sessions SET conversation = (
      SELECT count(*) FROM sessions AS earlier
      WHERE earlier.kind = 'coordinator'
        AND (earlier.created_at < sessions.created_at
             OR (earlier.created_at = sessions.created_at AND earlier.id <= sessions.id))
    )
    WHERE kind = 'coordinator'
    """

    create unique_index(:sessions, [:conversation])
  end

  def down do
    drop index(:sessions, [:conversation])

    alter table(:sessions) do
      remove :conversation
    end
  end
end
