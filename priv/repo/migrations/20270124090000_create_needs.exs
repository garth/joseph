defmodule Joseph.Repo.Migrations.CreateNeeds do
  use Ecto.Migration

  def change do
    # What waits for the user that is not a task's own state: for now the
    # messages of Joseph's that have buttons (Joseph.Needs). A row is
    # written with the message's event and settled when the server knows
    # the question is over. The table starts empty, so only questions
    # asked from this update on are listed.
    create table(:needs, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :kind, :string, null: false
      # The message: the conversation of Joseph's it is in and its number there.
      add :session_id, :binary_id, null: false
      add :seq, :integer, null: false
      add :title, :string, null: false
      # The task the message is about, and whether it waited when asked.
      add :task_id, :binary_id
      add :waits, :boolean, null: false, default: false
      add :settled_at, :utc_datetime_usec
      add :settled_how, :string
      add :answer, :string
      add :chosen, :string

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:needs, [:session_id, :seq])
    create index(:needs, [:settled_at])
    create index(:needs, [:task_id])
  end
end
