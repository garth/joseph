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
  end
end
