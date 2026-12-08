defmodule Joseph.Auth.Credential do
  @moduledoc "The optional password, as a salted PBKDF2 hash."

  use Ecto.Schema

  schema "credentials" do
    field :password_hash, :string
    field :salt, :string
    field :iterations, :integer

    timestamps(type: :utc_datetime_usec)
  end
end
