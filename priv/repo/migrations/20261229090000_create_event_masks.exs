defmodule Joseph.Repo.Migrations.CreateEventMasks do
  use Ecto.Migration

  # The masked copies of the events of Joseph's conversations, which are
  # what agents read of them (`Joseph.History.Masks`). The events are not
  # changed. The copies are made by `Joseph.History.Masker` after the
  # migration, at boot, newest conversation first; until an event has
  # one, an agent is given a placeholder in its place.
  def change do
    create table(:event_masks, primary_key: false) do
      add :session_id, references(:sessions, type: :binary_id, on_delete: :nothing),
        primary_key: true

      add :seq, :integer, primary_key: true
      add :version, :string, null: false
      add :kind, :string, null: false
      add :payload, :map, null: false
      add :sender, :string
      add :folded, :text
      add :withheld, :string

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end
  end
end
