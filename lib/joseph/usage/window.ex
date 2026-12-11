defmodule Joseph.Usage.Window do
  @moduledoc "The current reading of one window, or one model's limit, of a harness."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "usage_windows" do
    field :harness, :string
    field :window, :string
    field :label, :string
    field :model, :string
    field :minutes, :integer
    field :percent, :float
    field :resets_at, :utc_datetime
    field :observed_at, :utc_datetime_usec
    field :source, :string

    timestamps(type: :utc_datetime_usec)
  end
end
