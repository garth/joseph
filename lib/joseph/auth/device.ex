defmodule Joseph.Auth.Device do
  @moduledoc "A browser that has logged in, and how."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "devices" do
    field :name, :string
    field :token_hash, :string
    # How it logged in: `link`, `code` or `password`.
    field :method, :string
    field :last_seen_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    # The IANA zone the browser last reported, and when it did.
    field :time_zone, :string
    field :time_zone_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
