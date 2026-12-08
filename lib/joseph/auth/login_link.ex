defmodule Joseph.Auth.LoginLink do
  @moduledoc """
  A one-time login, made by `joseph login`. It can be used through its
  link or through its short code. Only the hashes of the two are stored.
  """

  use Ecto.Schema

  @primary_key {:token_hash, :string, autogenerate: false}

  schema "login_links" do
    field :code_hash, :string
    field :expires_at, :utc_datetime_usec
    field :used_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
