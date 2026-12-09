defmodule Joseph.Repo.Migrations.AddNamedWorkspaceIndex do
  use Ecto.Migration

  def change do
    # One live named workspace for each place in the vault.
    create unique_index(:workspaces, [:vault_path],
             where: "removed_at IS NULL AND type = 'named'"
           )
  end
end
