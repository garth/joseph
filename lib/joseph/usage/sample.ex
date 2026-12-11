defmodule Joseph.Usage.Sample do
  @moduledoc "One reading of one window, kept for about thirty days."

  use Ecto.Schema

  schema "usage_samples" do
    field :harness, :string
    field :window, :string
    field :model, :string
    field :percent, :float
    field :resets_at, :utc_datetime
    field :observed_at, :utc_datetime_usec
    field :source, :string
    # The account the harness had when the sample was taken (nil when no
    # source has named one), and its generation: a change of account or
    # plan starts a new one.
    field :account, :string
    field :generation, :integer, default: 0
  end
end
