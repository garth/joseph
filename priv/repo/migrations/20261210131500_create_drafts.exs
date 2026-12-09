defmodule Joseph.Repo.Migrations.CreateDrafts do
  use Ecto.Migration

  def change do
    # Messages the user put aside while writing them. There is one user, so
    # the rows belong to nobody in particular.
    create table(:drafts, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :body, :text, null: false
      # The device that stashed it, kept for the record. Not a reference: a
      # draft outlives the login it was written under.
      add :device, :binary_id

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:drafts, [:inserted_at])
  end
end
