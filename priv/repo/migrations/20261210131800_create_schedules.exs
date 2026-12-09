defmodule Joseph.Repo.Migrations.CreateSchedules do
  use Ecto.Migration

  # What the scheduler works out as it runs. A schedule's definition,
  # its time zone included, is its file in the vault, so nothing here has
  # to be kept for a schedule to be restored. Every time is an instant in
  # UTC.
  def change do
    create table(:schedules, primary_key: false) do
      add :id, :string, primary_key: true
      add :version, :string
      add :next_run_at, :utc_datetime_usec
      add :last_run_at, :utc_datetime_usec
      add :last_session_id, :binary_id
      add :last_outcome, :string
      add :failure_count, :integer, null: false, default: 0

      timestamps(type: :utc_datetime_usec)
    end
  end
end
