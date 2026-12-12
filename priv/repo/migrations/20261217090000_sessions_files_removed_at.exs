defmodule Joseph.Repo.Migrations.SessionsFilesRemovedAt do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      # When the clean-up found an archived session's files gone. Until
      # then `cleaned_up_at` says only that it has taken them over, and the
      # sweep tries again.
      add :files_removed_at, :utc_datetime_usec
    end

    execute backfill()
  end

  @doc false
  # Done already: a session whose scratch area or worktree is removed, or
  # whose workspace is one that is never removed. Every other session
  # marked as cleaned up is tried again by the next sweep, which removes
  # what can go and leaves what another task uses or holds work that is
  # not committed. The migration that added `cleaned_up_at` marked as
  # cleaned up every session archived before it, worktrees the old code had
  # kept among them. A workspace of type `none` says nothing of the
  # directory its session started in: the old clean-up marked it removed
  # before it removed that directory, and went on when that failed. So
  # those sessions, like those with no workspace, are tried again, and the
  # sweep looks at the directory itself.
  def backfill do
    """
    UPDATE sessions SET files_removed_at = cleaned_up_at
    WHERE cleaned_up_at IS NOT NULL
      AND workspace_id IN (
        SELECT id FROM workspaces
        WHERE (removed_at IS NOT NULL AND type IN ('scratch', 'repo'))
          OR type = 'named' OR lane = 'direct'
      )
    """
  end

  def down do
    alter table(:sessions) do
      remove :files_removed_at
    end
  end
end
