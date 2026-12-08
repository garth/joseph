defmodule Joseph.Push.Key do
  @moduledoc "The key pair that identifies this server to push services (VAPID)."

  use Ecto.Schema

  schema "push_keys" do
    field :public_key, :string
    field :private_key, :string

    timestamps(type: :utc_datetime_usec)
  end
end
