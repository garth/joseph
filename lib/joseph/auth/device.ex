defmodule Joseph.Auth.Device do
  @moduledoc "A browser that has logged in, and how."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "devices" do
    field :name, :string
    field :token_hash, :string
    # How it logged in: `link`, `code` or `password`, or `link_or_code`
    # for a device made before the two were told apart (15 December 2026).
    field :method, :string
    field :last_seen_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    # The newest login of another device this one has been told of.
    field :logins_seen_at, :utc_datetime_usec
    # When the other devices were told of this one's login, if they have
    # been (`Joseph.Push.Notifier`).
    field :alerted_at, :utc_datetime_usec
    # The IANA zone the browser last reported, and when it did.
    field :time_zone, :string
    field :time_zone_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
