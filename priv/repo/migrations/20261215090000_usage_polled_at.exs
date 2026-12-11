defmodule Joseph.Repo.Migrations.UsagePolledAt do
  use Ecto.Migration

  def change do
    alter table(:usage_harnesses) do
      # When each remote source was last asked, by source, so that a
      # restart keeps to the interval between polls as well as the floor.
      add :polled_at, :map
    end
  end
end
