defmodule Joseph.Repo.Migrations.CreateMessaging do
  use Ecto.Migration

  def change do
    # A link Joseph granted between two tasks, which lets each send the
    # other messages (Joseph.Messages). a_id sorts before b_id, so a pair
    # has one row while the link lasts. Each task's workspace is recorded
    # as it was at the grant.
    create table(:session_links) do
      add :a_id, :binary_id, null: false
      add :b_id, :binary_id, null: false
      add :purpose, :string, null: false
      add :a_workspace_type, :string
      add :a_repo, :string
      add :a_branch, :string
      add :a_lane, :string
      add :b_workspace_type, :string
      add :b_repo, :string
      add :b_branch, :string
      add :b_lane, :string
      add :granted_by, :binary_id
      add :rule, :string
      add :ended_at, :utc_datetime_usec
      add :ended_reason, :string

      timestamps(type: :utc_datetime_usec)
    end

    create index(:session_links, [:a_id])
    create index(:session_links, [:b_id])

    create unique_index(:session_links, [:a_id, :b_id],
             where: "ended_at IS NULL",
             name: :session_links_open_pair_index
           )

    # A thread of messages over one link. extended holds what Joseph added
    # to each limit when it resumed the chain.
    create table(:message_chains) do
      add :link_id, :integer, null: false
      add :status, :string, null: false, default: "active"
      add :started_at, :utc_datetime_usec, null: false
      add :paused_reason, :string
      add :paused_at, :utc_datetime_usec
      add :pauses, :integer, null: false, default: 0
      add :reminded_at, :utc_datetime_usec
      add :extended, :map, null: false, default: %{}
      add :decided_by, :binary_id
      add :decided_at, :utc_datetime_usec
      add :ended_reason, :string

      timestamps(type: :utc_datetime_usec)
    end

    create index(:message_chains, [:link_id])
    create index(:message_chains, [:status])

    # A message from one task to its peer. The body is the masked text,
    # and the raw text is kept nowhere. input_seq is the receiver's input,
    # once the message has been queued as one.
    create table(:messages) do
      add :chain_id, :integer, null: false
      add :hop, :integer, null: false
      add :from_id, :binary_id, null: false
      add :to_id, :binary_id, null: false
      add :link_id, :integer, null: false
      add :reply_to, :integer
      add :body, :text, null: false
      add :expects_reply, :boolean, null: false, default: false
      add :state, :string, null: false
      add :held_reason, :string
      add :input_seq, :integer
      add :key, :string
      add :no_reply_reported_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create index(:messages, [:chain_id])
    create index(:messages, [:from_id, :inserted_at])
    create index(:messages, [:to_id, :input_seq])
    create unique_index(:messages, [:from_id, :key])
  end
end
