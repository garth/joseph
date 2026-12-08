defmodule Joseph.Repo.Migrations.CreateWorkspaces do
  use Ecto.Migration

  def change do
    create table(:workspaces, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :type, :string, null: false
      add :path, :string
      add :repo, :string
      add :branch, :string
      add :vault_path, :string
      # Seconds a scratch area is kept after its sessions have finished.
      add :ttl, :integer
      add :promoted_at, :utc_datetime_usec
      add :removed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    # One live worktree for each branch of a repository.
    create unique_index(:workspaces, [:repo, :branch],
             where: "removed_at IS NULL AND type = 'repo'"
           )
  end
end
