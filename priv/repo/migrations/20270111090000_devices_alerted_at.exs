defmodule Joseph.Repo.Migrations.DevicesAlertedAt do
  use Ecto.Migration

  import Ecto.Query

  # What the notices of new logins need to know of each device.
  #
  # `alerted_at` is when the other devices had been told of its login
  # (`Joseph.Push.Notifier`). A login the server had not told of when it
  # stopped is told of when it starts again. The devices from before are
  # marked as told, so that an update sends nothing about them, but for
  # those of the last hour: the release before kept a login for up to a
  # minute before it told of it, and forgot it when it was stopped. One
  # that was told of may be told of twice.
  #
  # `login_seq` numbers the logins in the order they were recorded, and
  # `logins_seen_seq` is the number of the newest one a device has been
  # shown. It takes the place of `logins_seen_at`, whose column stays, so
  # that the release before this one can still run.
  #
  # `login_zone` is the zone a login's time is told in, set at the login.
  #
  # `revoked_by` is the device that logged this one out, itself or
  # another, for the Android app to say which it was.
  def up do
    alter table(:devices) do
      add :alerted_at, :utc_datetime_usec
      add :login_seq, :integer
      add :logins_seen_seq, :integer
      add :login_zone, :string
      add :revoked_by, :binary_id
    end

    flush()

    hour_ago = DateTime.add(DateTime.utc_now(), -1, :hour)

    repo().update_all(
      from(d in "devices",
        where: d.inserted_at < type(^hour_ago, :utc_datetime_usec),
        update: [set: [alerted_at: d.inserted_at]]
      ),
      []
    )

    execute("""
    UPDATE devices SET login_seq = (
      SELECT count(*) FROM devices AS d
      WHERE d.inserted_at < devices.inserted_at
        OR (d.inserted_at = devices.inserted_at AND d.id <= devices.id)
    )
    """)

    execute("""
    UPDATE devices SET logins_seen_seq = (
      SELECT max(d.login_seq) FROM devices AS d
      WHERE d.inserted_at <= devices.logins_seen_at
    )
    WHERE logins_seen_at IS NOT NULL
    """)

    create unique_index(:devices, [:login_seq])
  end

  def down do
    drop unique_index(:devices, [:login_seq])

    alter table(:devices) do
      remove :alerted_at
      remove :login_seq
      remove :logins_seen_seq
      remove :login_zone
      remove :revoked_by
    end
  end
end
