defmodule Joseph.Subscriptions.Told do
  @moduledoc """
  What the user was last told for one subscription, one topic and one
  group of states (`Joseph.Subscriptions.NUT`'s `power`, `comms` and
  `battery`), and when. `Joseph.Subscriptions.Dispatcher` reads it
  before notifying and writes it in the same transaction as the
  notification it sends (`Joseph.Subscriptions.Sent.record/5`), so that
  what it knows survives a reconnect and a restart of the server: a
  message the broker sends again, retained or replayed, that says what
  the user already knows tells nothing, however long ago that was.

  The topic is part of the key, so two UPSes that one subscription
  listens to (a list of topics, or a filter with `+` or `#`) each have
  states of their own.

  Rows stay when their subscription's file goes, so that a file put back
  under the same name carries on where it was.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Joseph.Repo

  @primary_key false

  schema "subscription_states" do
    field :subscription_id, :string, primary_key: true
    field :topic, :string, primary_key: true
    field :group, :string, primary_key: true
    field :state, :string
    field :told_at, :utc_datetime_usec
  end

  @doc """
  The last state the user was told for `subscription_id`, `topic` and
  `group`, or `nil`. Raises when the database cannot answer.
  """
  def get(subscription_id, topic, group) do
    Repo.one(
      from t in __MODULE__,
        where: t.subscription_id == ^subscription_id and t.topic == ^topic and t.group == ^group
    )
  end

  @doc "Every subscription's topics that have a state: `{subscription_id, topic}` pairs."
  def topics do
    Repo.all(from t in __MODULE__, distinct: true, select: {t.subscription_id, t.topic})
  end

  @doc "Records that the user was told `state` at `at`."
  def put(subscription_id, topic, group, state, at) do
    Repo.insert!(
      %__MODULE__{
        subscription_id: subscription_id,
        topic: topic,
        group: group,
        state: state,
        told_at: usec(at)
      },
      on_conflict: {:replace, [:state, :told_at]},
      conflict_target: [:subscription_id, :topic, :group]
    )
  end

  defp usec(at), do: at |> DateTime.to_unix(:microsecond) |> DateTime.from_unix!(:microsecond)
end
