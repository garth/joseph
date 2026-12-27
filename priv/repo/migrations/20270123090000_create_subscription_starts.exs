defmodule Joseph.Repo.Migrations.CreateSubscriptionStarts do
  use Ecto.Migration

  def change do
    # The last message of each topic a subscription asked for a task for,
    # by the hash of its payload (Joseph.Subscriptions.Seen).
    create table(:subscription_seen, primary_key: false) do
      add :subscription_id, :string, primary_key: true
      add :topic, :string, primary_key: true
      add :digest, :string, null: false
      add :seen_at, :utc_datetime_usec, null: false
    end

    # What each burst of messages did (Joseph.Subscriptions.Start).
    create table(:subscription_starts) do
      add :subscription_id, :string, null: false
      add :at, :utc_datetime_usec, null: false
      add :result, :string, null: false
      add :messages, :integer, null: false
      add :session_id, :binary_id
      add :error, :text
    end

    create index(:subscription_starts, [:subscription_id, :at])
  end
end
