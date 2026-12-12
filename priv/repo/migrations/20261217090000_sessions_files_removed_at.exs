defmodule Joseph.Repo.Migrations.SessionsFilesRemovedAt do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      # When the clean-up found an archived session's files gone. Until
      # then `cleaned_up_at` says only that it has taken them over, and the
      # sweep tries again.
      add :files_removed_at, :utc_datetime_usec
    end

    # Done already: a session whose workspace is gone, or is one that is
    # never removed. Every other session marked as cleaned up is tried
    # again by the next sweep, which removes what can go and leaves what
    # another task uses or holds work that is not committed. The migration
    # that added `cleaned_up_at` marked as cleaned up every session archived
    # before it, worktrees the old code had kept among them.
    execute """
    UPDATE sessions SET files_removed_at = cleaned_up_at
    WHERE cleaned_up_at IS NOT NULL
      AND workspace_id IN (
        SELECT id FROM workspaces
        WHERE removed_at IS NOT NULL OR type = 'named' OR lane = 'direct'
      )
    """
  end

  def down do
    alter table(:sessions) do
      remove :files_removed_at
    end
  end
end
