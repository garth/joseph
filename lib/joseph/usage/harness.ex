defmodule Joseph.Usage.Harness do
  @moduledoc "A harness's account and plan, and the state of its sources."

  use Ecto.Schema

  @primary_key {:harness, :string, autogenerate: false}

  schema "usage_harnesses" do
    field :account, :string
    field :plan, :string
    # When the account or plan last changed, which cleared the windows.
    field :changed_at, :utc_datetime_usec
    # Codex's `ordinaryUsageAllowed`.
    field :allowed, :boolean
    # The last error of each source whose last reading failed, by source:
    # `%{"kind" => ..., "at" => ...}`.
    field :errors, :map, default: %{}
    # Counts the changes of account or plan; each sample carries it.
    field :generation, :integer, default: 0
    # The earliest time each source may be asked again, by source, as
    # ISO 8601 text.
    field :not_before, :map, default: %{}
    # When each remote source was last asked, by source, as ISO 8601 text.
    field :polled_at, :map, default: %{}

    timestamps(type: :utc_datetime_usec)
  end
end
