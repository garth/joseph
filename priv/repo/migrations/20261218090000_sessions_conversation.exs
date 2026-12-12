defmodule Joseph.Repo.Migrations.SessionsConversation do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      # The number of a conversation with Joseph, a session of kind
      # `coordinator`: 1 for the first and one more for each after it,
      # given when the session is created. Other sessions have none.
      add :conversation, :integer
    end

    execute number()

    create unique_index(:sessions, [:conversation])
  end

  def down do
    drop index(:sessions, [:conversation])

    alter table(:sessions) do
      remove :conversation
    end
  end

  @doc false
  # The conversations so far, in the order they began, numbered in one
  # pass over Joseph's sessions by a window function, rather than by
  # counting the earlier ones for each, which read the table once a
  # conversation while the migration held the writer.
  def number do
    """
    UPDATE sessions SET conversation = numbered.number
    FROM (
      SELECT id, row_number() OVER (ORDER BY created_at, id) AS number
      FROM sessions
      WHERE kind = 'coordinator'
    ) AS numbered
    WHERE sessions.id = numbered.id
    """
  end
end
