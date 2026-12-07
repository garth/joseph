defmodule Joseph.Sessions.Input do
  @moduledoc """
  A message waiting in a session's input queue, or one that has left it.

  `seq` numbers the inputs of one session in arrival order and is separate
  from the event log's `seq`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @states ~w(queued delivered cancelled)

  @primary_key false

  schema "inputs" do
    field :session_id, :binary_id, primary_key: true
    field :seq, :integer, primary_key: true
    field :sender, :string
    field :device, :string
    field :idempotency_key, :string
    field :body, :string
    field :state, :string, default: "queued"

    timestamps(type: :utc_datetime_usec)
  end

  def states, do: @states

  def changeset(session_id, seq, attrs) do
    %__MODULE__{session_id: session_id, seq: seq}
    |> cast(attrs, [:sender, :device, :idempotency_key, :body])
    |> validate_required([:sender, :body])
    |> unique_constraint([:session_id, :idempotency_key])
  end
end
