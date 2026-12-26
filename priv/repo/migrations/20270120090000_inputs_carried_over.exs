defmodule Joseph.Repo.Migrations.InputsCarriedOver do
  use Ecto.Migration

  def change do
    # Marks a report that an ended conversation of Joseph's had not read.
    # It is older than whatever else waits in the queue of the conversation
    # that takes it over, and is given to the agent first
    # (Joseph.Tasks.Handover).
    alter table(:inputs) do
      add :carried_over, :boolean, null: false, default: false
    end
  end
end
