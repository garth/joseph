defmodule Joseph.Repo.Migrations.AddTimeZoneToDevices do
  use Ecto.Migration

  # The IANA name of the zone a browser last said it was in, and when it
  # said so. Both are empty until the browser next connects.
  def change do
    alter table(:devices) do
      add :time_zone, :string
      add :time_zone_at, :utc_datetime_usec
    end
  end
end
