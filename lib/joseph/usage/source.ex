defmodule Joseph.Usage.Source do
  @moduledoc """
  What the server knows of one source of one harness: when its latest
  answer was taken (`observed_at`), the account and plan that answer was
  about (and when the account last changed), whether it said the plan may be used (`allowed`, from Codex's
  `ordinaryUsageAllowed`), and the kind of error of the last reading when
  that failed. The answer's windows are `Joseph.Usage.Window` rows.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "usage_sources" do
    field :harness, :string
    field :source, :string
    field :observed_at, :utc_datetime_usec
    field :account, :string
    field :account_changed_at, :utc_datetime_usec
    field :plan, :string
    field :allowed, :boolean
    field :error, :string
    field :error_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
