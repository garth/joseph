defmodule Joseph.Repo.Migrations.CreateTopics do
  use Ecto.Migration

  def change do
    # The topics of one conversation with Joseph (one of Joseph's
    # sessions). A reset starts a new session, so it starts with none.
    create table(:topics) do
      add :session_id, references(:sessions, type: :binary_id, on_delete: :nothing), null: false
      add :name, :string, null: false
      # The name folded for case, which is what makes two names one topic.
      add :key, :string, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:topics, [:session_id, :key])

    # Which message is under which topic: a projection of the events of
    # Joseph's session, written with the event that files the message.
    create table(:message_topics, primary_key: false) do
      add :session_id, references(:sessions, type: :binary_id, on_delete: :nothing), null: false
      # The message's event: an input_queued from the user or a user_notified.
      add :seq, :integer, null: false
      add :topic_id, references(:topics, on_delete: :delete_all), null: false
      add :source, :string, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:message_topics, [:session_id, :seq, :topic_id])
    create index(:message_topics, [:topic_id])

    # The topics of a task, by name: a task can outlive the conversation
    # that started it, and its names are looked up in the one in use.
    create table(:task_topics, primary_key: false) do
      add :session_id, references(:sessions, type: :binary_id, on_delete: :nothing), null: false
      add :name, :string, null: false
      add :key, :string, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:task_topics, [:session_id, :key])
  end
end
