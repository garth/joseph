defmodule Joseph.Repo.Migrations.CreateSubscriptionHeld do
  use Ecto.Migration

  def change do
    # The notifications waiting for a subscription's rate
    # (Joseph.Subscriptions.Held), one for each subscription, topic and
    # group, so that one held when the server stops is still sent when it
    # is back.
    create table(:subscription_held, primary_key: false) do
      add :subscription_id, :string, null: false, primary_key: true
      add :topic, :string, null: false, primary_key: true
      add :group, :string, null: false, primary_key: true
      add :state, :string, null: false
      add :title, :string, null: false
      add :body, :string, null: false
      add :held_at, :utc_datetime_usec, null: false
    end
  end
end
