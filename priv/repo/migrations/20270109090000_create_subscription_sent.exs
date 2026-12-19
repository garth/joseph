defmodule Joseph.Repo.Migrations.CreateSubscriptionSent do
  use Ecto.Migration

  def change do
    # The notifications subscriptions sent (Joseph.Subscriptions.Sent):
    # written with what the user was told, in one transaction, and marked
    # as each kind of device is given it, so that one the server stopped
    # before giving out is given after a restart, and the hour's count of
    # what was sent survives a restart too.
    create table(:subscription_sent) do
      add :subscription_id, :string, null: false
      add :topic, :string, null: false
      add :group, :string, null: false
      add :tag, :string, null: false
      add :title, :string, null: false
      add :body, :string, null: false
      add :sent_at, :utc_datetime_usec, null: false
      add :apps_at, :utc_datetime_usec
      add :browsers_at, :utc_datetime_usec
    end

    create index(:subscription_sent, [:sent_at])
  end
end
