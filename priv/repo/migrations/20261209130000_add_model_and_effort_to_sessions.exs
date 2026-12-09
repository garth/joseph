defmodule Joseph.Repo.Migrations.AddModelAndEffortToSessions do
  use Ecto.Migration

  # `model` and `effort` are what the session was launched with, and NULL
  # means the harness was left to choose. Sessions made before this
  # migration were all launched that way, so NULL is right for them.
  # `model_in_use` and `effort_in_use` are what the harness last reported.
  def change do
    alter table(:sessions) do
      add :model, :string
      add :effort, :string
      add :model_in_use, :string
      add :effort_in_use, :string
    end
  end
end
