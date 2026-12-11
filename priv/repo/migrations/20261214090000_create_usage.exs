defmodule Joseph.Repo.Migrations.CreateUsage do
  use Ecto.Migration

  def change do
    # The latest figure for each allowance of a plan: how much of a window
    # is used, when it resets, when that was seen and where it came from.
    create table(:usage_windows, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :harness, :string, null: false
      # Names the window within its harness, such as five_hour or
      # seven_day:fable.
      add :key, :string, null: false
      add :label, :string, null: false
      # The model a limit is for, when it is not for the whole plan.
      add :model, :string
      add :window_minutes, :integer
      add :used_percent, :float
      add :resets_at, :utc_datetime
      # When the source took the figure, which can be long before the
      # server read it.
      add :observed_at, :utc_datetime_usec, null: false
      add :source, :string, null: false
      add :plan, :string

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:usage_windows, [:harness, :key])

    # Turns that failed because a limit was reached.
    create table(:usage_limit_hits, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :harness, :string, null: false
      add :model, :string
      # Not a reference: the record outlives nothing, but needs no join.
      add :session_id, :binary_id
      add :session_name, :string
      add :error, :string
      add :message, :text
      # What the message says: the harness's name for the limit, such as
      # Fable or session, and when it resets.
      add :limit, :string
      add :resets_at, :utc_datetime

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:usage_limit_hits, [:inserted_at])
  end
end
