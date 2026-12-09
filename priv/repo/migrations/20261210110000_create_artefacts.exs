defmodule Joseph.Repo.Migrations.CreateArtefacts do
  use Ecto.Migration

  def change do
    create table(:artefacts, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :session_id, references(:sessions, type: :binary_id, on_delete: :nothing), null: false
      add :workspace_id, :binary_id
      # What the task called it: a path, an address or a few words.
      add :path, :text, null: false
      # Where the copy is, from the top of the vault. Empty when nothing
      # was copied.
      add :vault_path, :text
      add :kind, :string, null: false
      add :summary, :text

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:artefacts, [:session_id])
  end
end
