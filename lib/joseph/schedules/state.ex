defmodule Joseph.Schedules.State do
  @moduledoc """
  What the scheduler knows about one schedule from running it: when it
  fires next, when it last fired and how that went. The definition is the
  schedule's file, and `version` is the version of the file these times
  were worked out from. `last_session_version` is the version of the
  file that started `last_session_id`, which a widget's feeder must still
  match (`Joseph.Widgets.Requests.feeder/1`). Every time is an instant in
  UTC.

  The row goes when its schedule is deleted, so a schedule made again
  under the same id starts with none.
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}

  schema "schedules" do
    field :version, :string
    field :next_run_at, :utc_datetime_usec
    field :last_run_at, :utc_datetime_usec
    field :last_session_id, :binary_id
    field :last_session_version, :string
    field :last_outcome, :string
    field :failure_count, :integer, default: 0

    timestamps(type: :utc_datetime_usec)
  end
end
