defmodule Joseph.Repo.Migrations.CreateAppKeys do
  use Ecto.Migration

  def change do
    # The public key of the Android app on a logged-in device
    # (Joseph.Phone), which the app proves it holds when it connects. One
    # for each device at most, and gone with the device.
    create table(:app_keys, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :device_id, references(:devices, type: :binary_id, on_delete: :delete_all), null: false
      add :public_key, :text, null: false
      add :app_version, :string
      add :connected_at, :utc_datetime_usec
      add :disconnected_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:app_keys, [:device_id])
    # The app says which key is its own when it connects, and the device
    # is looked up from the key.
    create unique_index(:app_keys, [:public_key])
  end
end
