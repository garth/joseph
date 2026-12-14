defmodule Joseph.Repo.Migrations.DropViewAndGuessFilings do
  use Ecto.Migration

  # The topic view a message was sent in and the quick guess no longer file
  # it (Joseph.Topics.project/1): a message from the user takes its topics
  # from Joseph. Every row with such a source on a user's message goes, and
  # those messages count as unfiled until Joseph or the backfill files
  # them. A message of Joseph's that took such a source from the message it
  # answered keeps its own rows, since its event still carries them.
  def up do
    execute("""
    DELETE FROM message_topics
    WHERE source IN ('view', 'classifier')
      AND EXISTS (
        SELECT 1 FROM events
        WHERE events.session_id = message_topics.session_id
          AND events.seq = message_topics.seq
          AND events.type = 'input_queued'
      )
    """)
  end

  def down, do: :ok
end
