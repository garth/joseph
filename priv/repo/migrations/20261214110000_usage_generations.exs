defmodule Joseph.Repo.Migrations.UsageGenerations do
  use Ecto.Migration

  def change do
    alter table(:usage_harnesses) do
      # Counts the changes of account or plan. Each sample carries the
      # generation it was taken in, so that a burn rate never mixes two
      # accounts' figures.
      add :generation, :integer, null: false, default: 0
      # The earliest time each source may be asked again, by source, so
      # that a restart keeps to Anthropic's floor and Retry-After.
      add :not_before, :map
    end

    alter table(:usage_samples) do
      add :account, :string
      add :generation, :integer, null: false, default: 0
    end

    create index(:usage_samples, [:harness, :generation, :window, :observed_at])
  end
end
