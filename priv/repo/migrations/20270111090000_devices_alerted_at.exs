defmodule Joseph.Repo.Migrations.DevicesAlertedAt do
  use Ecto.Migration

  # `alerted_at` is when the other devices had been told of a device's
  # login (`Joseph.Push.Notifier`). A login the server had not told of
  # when it stopped is told of when it starts again.
  #
  # The release before this one told of a login within a minute of it, or
  # not at all if it was stopped first. So a login is marked as told only
  # if that release went on running for an hour after it: the last thing
  # it wrote shows how long it ran, however long it then stayed stopped
  # before this update. Those of its last hour are told of again, and
  # one that was told of then may be told of twice.
  #
  # Earlier builds of this change added more columns here. They are in
  # `20270115090000_devices_login_seq.exs`, which adds those a database
  # lacks, since a version that has run is not run again.
  def up do
    alter table(:devices) do
      add :alerted_at, :utc_datetime_usec
    end

    flush()

    case last_running() do
      nil ->
        :ok

      last ->
        repo().query!(
          "UPDATE devices SET alerted_at = inserted_at WHERE inserted_at < ?",
          [last |> DateTime.add(-1, :hour) |> DateTime.to_iso8601()]
        )
    end
  end

  def down do
    alter table(:devices) do
      remove :alerted_at
    end
  end

  # The newest time the release before wrote down, of the events, the
  # usage samples and the devices' logins, logouts and use.
  defp last_running do
    %{rows: rows} =
      repo().query!("""
      SELECT max(at) FROM (
        SELECT max(inserted_at) AS at FROM events
        UNION ALL SELECT max(observed_at) FROM usage_samples
        UNION ALL SELECT max(inserted_at) FROM devices
        UNION ALL SELECT max(last_seen_at) FROM devices
        UNION ALL SELECT max(revoked_at) FROM devices
      )
      """)

    with [[at]] when is_binary(at) <- rows,
         {:ok, at, _offset} <- DateTime.from_iso8601(at) do
      at
    else
      _ -> nil
    end
  end
end
