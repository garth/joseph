defmodule Joseph.Sessions.Input do
  @moduledoc """
  A message waiting in a session's input queue, or one that has left it.

  `seq` numbers the inputs of one session in arrival order and is separate
  from the event log's `seq`.

  Its `state` is one of:

    * `queued`: accepted, and not yet given to the agent
    * `sent`: given to the agent in the middle of a turn, to be read at its
      next step. Nothing says when the agent reads it, so it stays `sent`
      until the turn ends or the session shows it to the agent again
    * `delivered`: the agent has it. An input shown in the refusal of a
      `complete_task` counts once that answer has been sent
    * `cancelled`: cancelled, alone or with the session, before the agent
      had it
    * `undelivered`: the session failed before the agent had it
  """

  use Ecto.Schema
  import Ecto.Changeset

  @states ~w(queued sent delivered cancelled undelivered)
  @outstanding ~w(queued sent)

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

  @doc "The states of an input that the agent is not yet known to have."
  def outstanding_states, do: @outstanding

  def changeset(session_id, seq, attrs) do
    %__MODULE__{session_id: session_id, seq: seq}
    |> cast(attrs, [:sender, :device, :idempotency_key, :body])
    |> validate_required([:sender, :body])
    |> unique_constraint([:session_id, :sender, :idempotency_key])
  end
end
