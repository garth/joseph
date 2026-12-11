defmodule Joseph.Usage.Window do
  @moduledoc """
  One window in a source's latest answer: how much of it was used, when
  it resets and when the source took the figure. There is one row for
  each harness, source and `key`, and a source's next answer replaces all
  of its rows (`Joseph.Usage.record/3`).
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "usage_windows" do
    field :harness, :string
    field :source, :string
    field :key, :string
    field :label, :string
    field :model, :string
    field :window_minutes, :integer
    field :used_percent, :float
    field :resets_at, :utc_datetime
    field :observed_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
