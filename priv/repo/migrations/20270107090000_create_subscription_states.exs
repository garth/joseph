defmodule Joseph.Repo.Migrations.CreateSubscriptionStates do
  use Ecto.Migration

  def change do
    # What the user was last told for each subscription, topic and group
    # of states (Joseph.Subscriptions.Told), so that a message replayed
    # after a reconnect or a restart that says the same tells nothing.
    create table(:subscription_states, primary_key: false) do
      add :subscription_id, :string, null: false, primary_key: true
      add :topic, :string, null: false, primary_key: true
      add :group, :string, null: false, primary_key: true
      add :state, :string, null: false
      add :told_at, :utc_datetime_usec, null: false
    end
  end
end
