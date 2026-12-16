defmodule Joseph.Repo.Migrations.CreateWorkspaceIcons do
  use Ecto.Migration

  def change do
    # The icon of a project: a listed repository (kind repo) or a named
    # workspace (kind named), by its name (Joseph.Workspaces.Icons). A row
    # with no type says the user took the icon away, so that looking for
    # a favicon does not put one back.
    create table(:workspace_icons, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :kind, :string, null: false
      add :name, :string, null: false
      add :type, :string
      add :data, :binary
      add :width, :integer
      add :height, :integer
      add :sha256, :string
      add :source, :string, null: false
      add :origin, :string

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:workspace_icons, [:kind, :name])
  end
end
