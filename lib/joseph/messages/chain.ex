defmodule Joseph.Messages.Chain do
  @moduledoc """
  A thread of messages over one link (`Joseph.Messages`). Its `status` is
  `active`, `paused` (a limit tripped, and Joseph decides) or `ended`.
  `extended` holds what Joseph added to each limit when it resumed the
  chain, by the limit's name, and `pauses` counts the times it paused.
  """

  use Ecto.Schema

  schema "message_chains" do
    field :link_id, :integer
    field :status, :string, default: "active"
    field :started_at, :utc_datetime_usec
    field :paused_reason, :string
    field :paused_at, :utc_datetime_usec
    field :pauses, :integer, default: 0
    field :reminded_at, :utc_datetime_usec
    field :extended, :map, default: %{}
    field :decided_by, :binary_id
    field :decided_at, :utc_datetime_usec
    field :ended_reason, :string

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The chain's ID as agents and events see it: `c_12`."
  def ref(%__MODULE__{id: id}), do: "c_#{id}"
  def ref(id) when is_integer(id), do: "c_#{id}"
end
