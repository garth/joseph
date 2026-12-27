defmodule Joseph.Repo.Migrations.DevicesLastUse do
  use Ecto.Migration

  # A device that has not been used for 30 days is logged out from this
  # release on (`Joseph.Auth`). Until now only a request was recorded as
  # use, so a tab or an app that stayed connected can look unused while it
  # is not. What else shows that a device was there is taken into account
  # here, once: when its page last reported a time zone, and when its app
  # last connected or lost its connection.
  #
  # The times are text of one format, which sorts as the times do. A
  # scalar `max` is null if any of its arguments is, hence the `coalesce`.
  def up do
    execute """
    UPDATE devices SET last_seen_at = max(
      coalesce(last_seen_at, inserted_at),
      coalesce(time_zone_at, ''),
      coalesce((
        SELECT max(coalesce(k.connected_at, ''), coalesce(k.disconnected_at, ''))
        FROM app_keys k WHERE k.device_id = devices.id
      ), '')
    )
    WHERE revoked_at IS NULL
    """
  end

  def down, do: :ok
end
