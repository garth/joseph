defmodule Joseph.Subscriptions.Told do
  @moduledoc """
  What the user was last told for one subscription and one group of
  states (`Joseph.Subscriptions.NUT`'s `power`, `comms` and `battery`),
  and when. `Joseph.Subscriptions.Dispatcher` reads it before notifying
  and writes it just before sending, so that what it knows survives a reconnect and a
  restart of the server: a message the broker sends again, retained or
  replayed, that says what the user already knows tells nothing.

  Rows stay when their subscription's file goes, so that a file put back
  under the same name carries on where it was.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Joseph.Repo

  @primary_key false

  schema "subscription_states" do
    field :subscription_id, :string, primary_key: true
    field :group, :string, primary_key: true
    field :state, :string
    field :told_at, :utc_datetime_usec
  end

  @doc "The last state the user was told for `subscription_id` and `group`, or `nil`."
  def get(subscription_id, group) do
    Repo.one(
      from t in __MODULE__, where: t.subscription_id == ^subscription_id and t.group == ^group
    )
  end

  @doc "Records that the user was told `state` at `at`."
  def put(subscription_id, group, state, at) do
    at = at |> DateTime.to_unix(:microsecond) |> DateTime.from_unix!(:microsecond)

    Repo.insert!(
      %__MODULE__{subscription_id: subscription_id, group: group, state: state, told_at: at},
      on_conflict: {:replace, [:state, :told_at]},
      conflict_target: [:subscription_id, :group]
    )
  end
end
