defmodule Joseph.Repo.Migrations.CreateUsage do
  use Ecto.Migration

  def change do
    # Each harness's account and plan as its sources last said, and the
    # state of its sources. A change of account clears its windows.
    create table(:usage_harnesses, primary_key: false) do
      add :harness, :string, primary_key: true
      add :account, :string
      add :plan, :string
      add :changed_at, :utc_datetime_usec
      add :allowed, :boolean
      # The last error of each source that failed, by source.
      add :errors, :map

      timestamps(type: :utc_datetime_usec)
    end

    # The current reading of each window, which is what the page shows.
    create table(:usage_windows, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :harness, :string, null: false
      add :window, :string, null: false
      add :label, :string, null: false
      add :model, :string
      add :minutes, :integer
      add :percent, :float
      add :resets_at, :utc_datetime
      add :observed_at, :utc_datetime_usec
      add :source, :string

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:usage_windows, [:harness, :window])

    # Every reading, for the burn rate of later phases. Pruned after about
    # thirty days.
    create table(:usage_samples) do
      add :harness, :string, null: false
      add :window, :string, null: false
      add :model, :string
      add :percent, :float, null: false
      add :resets_at, :utc_datetime
      add :observed_at, :utc_datetime_usec, null: false
      add :source, :string, null: false
    end

    create index(:usage_samples, [:harness, :window, :observed_at])
    create index(:usage_samples, [:observed_at])
  end
end
