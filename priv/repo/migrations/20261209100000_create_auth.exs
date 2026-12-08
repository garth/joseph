defmodule Joseph.Repo.Migrations.CreateAuth do
  use Ecto.Migration

  def change do
    # A browser that has logged in.
    create table(:devices, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :token_hash, :string, null: false
      # How it logged in: "link" or "password".
      add :method, :string, null: false
      add :last_seen_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:devices, [:token_hash])

    # A one-time link made by `joseph login`.
    create table(:login_links, primary_key: false) do
      add :token_hash, :string, primary_key: true
      add :expires_at, :utc_datetime_usec, null: false
      add :used_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    # The optional password. There is one row at most, with id 1.
    create table(:credentials) do
      add :password_hash, :string, null: false
      add :salt, :string, null: false
      add :iterations, :integer, null: false

      timestamps(type: :utc_datetime_usec)
    end
  end
end
