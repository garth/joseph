defmodule Joseph.Repo.Migrations.SessionsCleanedUpAt do
  use Ecto.Migration

  def up do
    alter table(:sessions) do
      # When the files an archived session left on disk were removed. Until
      # then they are kept for the grace period, and unarchiving gets them
      # back.
      add :cleaned_up_at, :utc_datetime_usec
    end

    # Sessions archived before the grace period had their files removed
    # when they were archived.
    execute "UPDATE sessions SET cleaned_up_at = COALESCE(archived_at, updated_at) WHERE status = 'archived'"
  end

  def down do
    alter table(:sessions) do
      remove :cleaned_up_at
    end
  end
end
