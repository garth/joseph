defmodule Joseph.Usage.Hit do
  @moduledoc "A turn that failed because a plan's limit was reached."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "usage_limit_hits" do
    field :harness, :string
    field :model, :string
    field :session_id, :binary_id
    field :session_name, :string
    field :error, :string
    field :message, :string
    # What the message says: the harness's name for the limit and when it
    # resets (`Joseph.Usage.LimitMessage`).
    field :limit, :string
    field :resets_at, :utc_datetime
    # The window the message names, if it names one.
    field :key, :string
    field :label, :string
    field :window_model, :string
    field :window_minutes, :integer
    # The account the harness was on, as its sources last said.
    field :account, :string

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
