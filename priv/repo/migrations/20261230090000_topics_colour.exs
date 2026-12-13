defmodule Joseph.Repo.Migrations.TopicsColour do
  use Ecto.Migration

  def up do
    # The colour a topic is drawn in, numbered from 1 (Joseph.Topics). It
    # is given when the projection makes the topic, so `rebuild/1` gives
    # the same one again. General has none: it is drawn in the neutral
    # colour.
    alter table(:topics) do
      add :colour, :integer
    end

    flush()

    # The topics made before this get theirs in the order they were made,
    # as the projection would have given them in a conversation with no
    # merges.
    execute("""
    UPDATE topics SET colour = (
      SELECT COUNT(*) FROM topics AS earlier
      WHERE earlier.session_id = topics.session_id
        AND earlier.id < topics.id
        AND earlier.key != 'general'
    ) % 12 + 1
    WHERE key != 'general'
    """)
  end

  def down do
    alter table(:topics) do
      remove :colour
    end
  end
end
