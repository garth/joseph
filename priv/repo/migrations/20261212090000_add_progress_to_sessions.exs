defmodule Joseph.Repo.Migrations.AddProgressToSessions do
  use Ecto.Migration

  def change do
    # How much the session upstream hears of a task's progress: off,
    # important or all. `nil` follows the setting in the web app.
    alter table(:sessions) do
      add :progress, :string
    end
  end
end
