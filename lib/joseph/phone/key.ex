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
    # Whether the user has let Joseph ask where the phone is, as the app
    # last said (`Joseph.Phone.Location`).
    field :location, :boolean, default: false
    # When the phone was asked where it is in the last hour, in
    # milliseconds, and never where it was.
    field :location_asked, {:array, :integer}, default: []
    # Where the phone last said adb is reached on it (`Joseph.Phone.Adb`).
    field :adb_address, :string
    field :adb_port, :integer
    field :adb_kind, :string
    field :adb_node, :string
    field :adb_at, :utc_datetime_usec
    field :connected_at, :utc_datetime_usec
    field :disconnected_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
