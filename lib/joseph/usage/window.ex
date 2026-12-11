defmodule Joseph.Usage.Window do
  @moduledoc """
  The latest figure for one allowance of a plan: how much of a window is
  used, when the window resets, when the figure was taken and where it
  came from. There is one row for each harness and `key`.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "usage_windows" do
    field :harness, :string
    field :key, :string
    field :label, :string
    field :model, :string
    field :window_minutes, :integer
    field :used_percent, :float
    field :resets_at, :utc_datetime
    field :observed_at, :utc_datetime_usec
    field :source, :string
    field :plan, :string

    timestamps(type: :utc_datetime_usec)
  end
end
