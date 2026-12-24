defmodule Joseph.Repo.Migrations.DevicesAlertedAt do
  use Ecto.Migration

  # `alerted_at` is when the other devices had been told of a device's
  # login (`Joseph.Push.Notifier`). A login the server had not told of
  # when it stopped is told of when it starts again.
  #
  # The devices from before are marked as told, so that an update sends
  # nothing about them, but for those of the last hour: the release before
  # kept a login for up to a minute before it told of it, and forgot it
  # when it was stopped. One that was told of may be told of twice.
  #
  # Earlier builds of this change added more columns here. They are in
  # `20270115090000_devices_login_seq.exs`, which adds those a database
  # lacks, since a version that has run is not run again.
  def up do
    alter table(:devices) do
      add :alerted_at, :utc_datetime_usec
    end

    flush()

    hour_ago = DateTime.add(DateTime.utc_now(), -1, :hour)

    repo().query!(
      "UPDATE devices SET alerted_at = inserted_at WHERE inserted_at < ?",
      [DateTime.to_iso8601(hour_ago)]
    )
  end

  def down do
    alter table(:devices) do
      remove :alerted_at
    end
  end
end
