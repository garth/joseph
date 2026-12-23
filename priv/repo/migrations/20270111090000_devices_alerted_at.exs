defmodule Joseph.Repo.Migrations.DevicesAlertedAt do
  use Ecto.Migration

  # When the other devices were told of a device's login
  # (`Joseph.Push.Notifier`). A login the server had not told of when it
  # stopped is told of when it starts again. The devices from before were
  # told by the release that made them, or not at all, and are marked as
  # told, so that an update sends nothing about them.
  def up do
    alter table(:devices) do
      add :alerted_at, :utc_datetime_usec
    end

    execute("UPDATE devices SET alerted_at = inserted_at")
  end

  def down do
    alter table(:devices) do
      remove :alerted_at
    end
  end
end
