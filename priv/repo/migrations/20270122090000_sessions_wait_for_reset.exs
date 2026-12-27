defmodule Joseph.Repo.Migrations.SessionsWaitForReset do
  use Ecto.Migration

  def change do
    # A task that waits for a harness's usage limit to reset names the
    # harness here, and the time it is tried again once that is known
    # (Joseph.Tasks.Resets).
    alter table(:sessions) do
      add :wait_for, :string
      add :wait_until, :utc_datetime_usec
    end

    create index(:sessions, [:wait_for], where: "wait_for IS NOT NULL")
  end
end
