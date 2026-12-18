defmodule Joseph.Repo.Migrations.InputsKeyPerSender do
  use Ecto.Migration

  def change do
    # An input's idempotency key is the sender's own: two senders can use
    # the same key for a session without one's input being taken for the
    # other's. A task's reports upstream have keys the server makes, such
    # as input_requested:<task>:<seq>, and a key another sender chose to
    # send to the same session must not stand in for one (review of #227).
    drop unique_index(:inputs, [:session_id, :idempotency_key])
    create unique_index(:inputs, [:session_id, :sender, :idempotency_key])
  end
end
