defmodule Joseph.Auth.LoginLink do
  @moduledoc "A one-time login link. Only the hash of its token is stored."

  use Ecto.Schema

  @primary_key {:token_hash, :string, autogenerate: false}

  schema "login_links" do
    field :expires_at, :utc_datetime_usec
    field :used_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
