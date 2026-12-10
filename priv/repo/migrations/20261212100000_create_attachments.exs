defmodule Joseph.Repo.Migrations.CreateAttachments do
  use Ecto.Migration

  def change do
    # Files the user attached to a message. The file itself is in the
    # uploads location, in a folder named after the row's id.
    create table(:attachments, primary_key: false) do
      add :id, :binary_id, primary_key: true
      # The session the message was sent to. Not a reference, as with the
      # other tables that name a session.
      add :session_id, :binary_id, null: false
      # The name the browser gave, for people to read. Never a path.
      add :name, :string, null: false
      # The name of the file on disk, which the server made.
      add :stored_name, :string, null: false
      add :content_type, :string, null: false
      add :size, :integer, null: false
      add :device, :string

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:attachments, [:session_id])
  end
end
