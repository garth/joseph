defmodule Joseph.Repo.Migrations.CreateAppNotices do
  use Ecto.Migration

  def change do
    # Whether the Android app on a device is sent notifications.
    alter table(:app_keys) do
      add :notifications, :boolean, null: false, default: true
    end

    # What the server has for an app that it has not been able to hand
    # over yet, or may still have to take back (Joseph.Phone.Outbox): a
    # notification to show, or the word to clear one. The numbers give
    # the order they are sent in.
    create table(:app_notices) do
      add :device_id, references(:devices, type: :binary_id, on_delete: :delete_all), null: false
      add :kind, :string, null: false
      add :tag, :string
      add :category, :string
      add :payload, :map
      add :sent_at, :utc_datetime_usec
      add :delivered_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:app_notices, [:device_id, :id])
  end
end
