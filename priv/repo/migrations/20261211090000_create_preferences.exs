defmodule Joseph.Repo.Migrations.CreatePreferences do
  use Ecto.Migration

  def change do
    # What the user chose in the web app, one row for each setting. A
    # setting with no row falls back to the configuration.
    create table(:preferences, primary_key: false) do
      add :key, :string, primary_key: true
      add :value, :string, null: false

      timestamps(type: :utc_datetime_usec)
    end
  end
end
