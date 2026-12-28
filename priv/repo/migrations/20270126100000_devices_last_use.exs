defmodule Joseph.Repo.Migrations.DevicesLastUse do
  use Ecto.Migration

  # A device that has not been used for 30 days is logged out from this
  # release on (`Joseph.Auth`). Until now only a request was recorded as
  # use, so nothing in the database tells a tab that has been open for
  # weeks from one that was closed then. Every device that is logged in
  # therefore gets the whole 30 days from the update.
  #
  # The time is written as the adapter writes one, since the two are
  # compared as text.
  def up do
    alter table(:devices) do
      add :editor_restart_owed, :boolean, null: false, default: false
    end

    execute """
    UPDATE devices SET last_seen_at = strftime('%Y-%m-%dT%H:%M:%f000Z', 'now')
    WHERE revoked_at IS NULL
    """
  end

  def down do
    alter table(:devices) do
      remove :editor_restart_owed
    end
  end
end
