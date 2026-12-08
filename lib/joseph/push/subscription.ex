defmodule Joseph.Push.Subscription do
  @moduledoc "Where one device's browser receives push messages."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "push_subscriptions" do
    field :device_id, :binary_id
    field :endpoint, :string
    field :p256dh, :string
    field :auth, :string

    timestamps(type: :utc_datetime_usec)
  end
end
