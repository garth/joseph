defmodule Joseph.Repo.Migrations.AddPrUrlToSessions do
  use Ecto.Migration

  # The address of the pull request a task opened for its branch. NULL for
  # a task with none, which is every session made before this migration.
  def change do
    alter table(:sessions) do
      add :pr_url, :string
    end
  end
end
