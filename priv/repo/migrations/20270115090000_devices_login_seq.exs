defmodule Joseph.Repo.Migrations.DevicesLoginSeq do
  use Ecto.Migration

  # What else the notices of new logins need to know of each device.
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
  #
  # `place_until` is when the older record whose place a device took
  # (`place_seq`) was logged out, the end of the time it holds from it.
  #
  # Earlier builds of this change added some of these columns in
  # `20270111090000_devices_alerted_at.exs`, so each is added only where
  # it is missing, and numbered only when it is new.
  def up do
    have = columns()
    new? = &(&1 not in have)

    if Enum.any?(~w(login_seq logins_seen_seq login_zone revoked_by place_until), new?) do
      alter table(:devices) do
        if new?.("login_seq"), do: add(:login_seq, :integer)
        if new?.("logins_seen_seq"), do: add(:logins_seen_seq, :integer)
        if new?.("login_zone"), do: add(:login_zone, :string)
        if new?.("revoked_by"), do: add(:revoked_by, :binary_id)
        if new?.("place_until"), do: add(:place_until, :utc_datetime_usec)
      end

      flush()
    end

    if new?.("login_seq") do
      execute("""
      UPDATE devices SET login_seq = (
        SELECT count(*) FROM devices AS d
        WHERE d.inserted_at < devices.inserted_at
          OR (d.inserted_at = devices.inserted_at AND d.id <= devices.id)
      )
      """)
    end

    if new?.("logins_seen_seq") do
      execute("""
      UPDATE devices SET logins_seen_seq = (
        SELECT max(d.login_seq) FROM devices AS d
        WHERE d.inserted_at <= devices.logins_seen_at
      )
      WHERE logins_seen_at IS NOT NULL
      """)
    end

    create_if_not_exists unique_index(:devices, [:login_seq])
  end

  def down do
    drop_if_exists unique_index(:devices, [:login_seq])

    alter table(:devices) do
      remove :login_seq
      remove :logins_seen_seq
      remove :login_zone
      remove :revoked_by
      remove :place_until
    end
  end

  defp columns do
    %{rows: rows} = repo().query!("PRAGMA table_info(devices)")
    Enum.map(rows, fn [_cid, name | _] -> name end)
  end
end
