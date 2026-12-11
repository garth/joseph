defmodule Joseph.Repo.Migrations.KeyPreferencesByHarness do
  use Ecto.Migration

  # A model and an effort chosen in the web app now belong to a harness,
  # and their keys end in its name. Until now there was only Claude Code.
  @keys ~w(coordinator.model coordinator.effort delegation.default_model delegation.default_effort)

  def up do
    for key <- @keys do
      execute("UPDATE preferences SET key = '#{key}:claude-code' WHERE key = '#{key}'")
    end
  end

  def down do
    for key <- @keys do
      execute("DELETE FROM preferences WHERE key LIKE '#{key}:%' AND key <> '#{key}:claude-code'")
      execute("UPDATE preferences SET key = '#{key}' WHERE key = '#{key}:claude-code'")
    end

    execute(
      "DELETE FROM preferences WHERE key IN ('coordinator.harness', 'delegation.default_harness')"
    )
  end
end
