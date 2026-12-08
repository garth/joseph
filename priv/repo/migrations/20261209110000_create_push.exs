defmodule Joseph.Repo.Migrations.CreatePush do
  use Ecto.Migration

  def change do
    # Where a device's browser receives push messages.
    create table(:push_subscriptions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :device_id, references(:devices, type: :binary_id, on_delete: :delete_all), null: false
      add :endpoint, :text, null: false
      add :p256dh, :string, null: false
      add :auth, :string, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:push_subscriptions, [:endpoint])
    create index(:push_subscriptions, [:device_id])

    # The key pair that identifies this server to push services. There is
    # one row at most, with id 1.
    create table(:push_keys) do
      add :public_key, :string, null: false
      add :private_key, :string, null: false

      timestamps(type: :utc_datetime_usec)
    end
  end
end
