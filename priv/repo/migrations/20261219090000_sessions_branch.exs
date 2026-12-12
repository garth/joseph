defmodule Joseph.Repo.Migrations.SessionsBranch do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      # The task branch the session asked for, when its workspace is a
      # worktree on one. The worktree's row can come to name another branch
      # while the session waits to start, and the check before it starts
      # is against this.
      add :branch, :string
    end

    execute backfill()
  end

  def down do
    alter table(:sessions) do
      remove :branch
    end
  end

  @doc false
  # Sessions made before the column was there asked for the branch their
  # worktree names now.
  def backfill do
    """
    UPDATE sessions SET branch = (
      SELECT w.branch FROM workspaces w
      WHERE w.id = sessions.workspace_id
        AND w.type = 'repo' AND (w.lane IS NULL OR w.lane <> 'direct')
    )
    WHERE branch IS NULL AND workspace_id IS NOT NULL
    """
  end
end
