defmodule Joseph.Sessions.Event do
  @moduledoc """
  One entry in a session's append-only event log, identified by
  `session_id` and `seq`. Events are never updated or deleted.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false

  schema "events" do
    field :session_id, :binary_id, primary_key: true
    field :seq, :integer, primary_key: true
    field :type, :string
    field :sender, :string, default: "server"
    field :device, :string
    field :chain_id, :string
    field :hop, :integer
    field :payload, :map, default: %{}

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc """
  Builds the changeset for event number `seq` of a session.

  The payload is passed through JSON so that a live event carries the same
  string keys as one replayed from the database.
  """
  def changeset(session_id, seq, attrs) do
    %__MODULE__{session_id: session_id, seq: seq}
    |> cast(attrs, [:type, :sender, :device, :chain_id, :hop, :payload])
    |> validate_required([:type, :sender])
    |> validate_number(:hop, greater_than_or_equal_to: 0)
    |> update_change(:payload, &normalise_payload/1)
  end

  defp normalise_payload(payload), do: payload |> Jason.encode!() |> Jason.decode!()
end
