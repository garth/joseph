defmodule Joseph.Repo.Migrations.AddLaneToWorkspaces do
  use Ecto.Migration

  def change do
    alter table(:workspaces) do
      # `direct` for the checkout of a repository's default branch that
      # tasks take turns in. Empty for a task branch's worktree.
      add :lane, :string
    end

    # One direct checkout for each repository.
    create unique_index(:workspaces, [:repo],
             where: "removed_at IS NULL AND type = 'repo' AND lane = 'direct'"
           )
  end
end
