defmodule Joseph.Phone.Notice do
  @moduledoc """
  One thing the server has for the Android app on a device
  (`Joseph.Phone.Outbox`): a notification to show (`notify`) or the word
  to clear one (`dismiss`).
  """

  use Ecto.Schema

  schema "app_notices" do
    field :device_id, :binary_id
    field :kind, :string
    field :tag, :string
    field :category, :string
    # A notification's words, kept only until the app has them.
    field :payload, :map
    # When it was first put on a connection, and when the app said it had it.
    field :sent_at, :utc_datetime_usec
    field :delivered_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
