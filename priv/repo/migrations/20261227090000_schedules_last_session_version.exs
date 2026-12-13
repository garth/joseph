defmodule Joseph.Repo.Migrations.SchedulesLastSessionVersion do
  use Ecto.Migration

  # The version of the schedule's file that started `last_session_id`. A
  # run is a widget's feeder only while the schedule is still at that
  # version, so a schedule replaced, or deleted and made again under the
  # same id, gives no earlier run its right to write. Rows from before
  # have none, and their runs only ask.
  def change do
    alter table(:schedules) do
      add :last_session_version, :string
    end
  end
end
