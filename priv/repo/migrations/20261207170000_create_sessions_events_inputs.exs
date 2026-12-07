defmodule Joseph.Repo.Migrations.CreateSessionsEventsInputs do
  use Ecto.Migration

  def change do
    create table(:sessions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :kind, :string, null: false
      add :name, :string
      add :status, :string, null: false
      add :harness, :string
      add :native_session_id, :string
      add :container_id, :string
      # No foreign key yet: the workspaces table arrives with workspace support.
      add :workspace_id, :binary_id
      add :parent_id, references(:sessions, type: :binary_id, on_delete: :nothing)
      add :origin, :string, null: false
      add :priority, :integer, null: false, default: 0
      add :config_version, :string
      add :archived_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, inserted_at: :created_at)
    end

    create index(:sessions, [:status])
    create index(:sessions, [:parent_id])
    create index(:sessions, [:workspace_id])

    create table(:events, primary_key: false) do
      add :session_id, references(:sessions, type: :binary_id, on_delete: :nothing),
        primary_key: true

      add :seq, :integer, primary_key: true
      add :type, :string, null: false
      add :sender, :string, null: false
      add :device, :string
      add :chain_id, :string
      add :hop, :integer
      add :payload, :map, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:events, [:chain_id])

    create table(:inputs, primary_key: false) do
      add :session_id, references(:sessions, type: :binary_id, on_delete: :nothing),
        primary_key: true

      add :seq, :integer, primary_key: true
      add :sender, :string, null: false
      add :device, :string
      add :idempotency_key, :string
      add :body, :text, null: false
      add :state, :string, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:inputs, [:session_id, :idempotency_key])
    create index(:inputs, [:session_id, :state, :seq])
  end
end
