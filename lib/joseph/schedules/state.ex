defmodule Joseph.Schedules.State do
  @moduledoc """
  What the scheduler knows about one schedule from running it: when it
  fires next, when it last fired and how that went. The definition is the
  schedule's file, and `version` is the version of the file these times
  were worked out from. Every time is an instant in UTC.
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}

  schema "schedules" do
    field :version, :string
    field :next_run_at, :utc_datetime_usec
    field :last_run_at, :utc_datetime_usec
    field :last_session_id, :binary_id
    field :last_outcome, :string
    field :failure_count, :integer, default: 0

    timestamps(type: :utc_datetime_usec)
  end
end
