defmodule Joseph.Phone.Key do
  @moduledoc """
  The public key of the Android app on one device, and when the app last
  connected with it. The private half never leaves the phone.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "app_keys" do
    field :device_id, :binary_id
    # The key as X.509 SubjectPublicKeyInfo, in Base64.
    field :public_key, :string
    field :app_version, :string
    # Whether the app is sent notifications (`Joseph.Phone.Outbox`).
    field :notifications, :boolean, default: true
    field :connected_at, :utc_datetime_usec
    field :disconnected_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
