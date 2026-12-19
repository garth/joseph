defmodule Joseph.Subscriptions.Held do
  @moduledoc """
  The notifications waiting for a subscription's rate
  (`Joseph.Subscriptions.Dispatcher`), the newest of each group, so that
  one held when the server stops, as it may well during a power cut, is
  still sent when the server is back. The broker does not send it again:
  the server listens at QoS 0, and the UPS's events are not retained.

  A row is written when a group starts to wait or its state changes
  while it waits, and goes when the notification is sent or dropped. A
  newer message with the same state only changes the copy in memory, so
  a flood of messages does not become a flood of writes; after a
  restart, the body may be a few minutes older than the last message.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Joseph.Repo

  @primary_key false

  schema "subscription_held" do
    field :subscription_id, :string, primary_key: true
    field :group, :string, primary_key: true
    field :state, :string
    field :lasting, :boolean, default: false
    field :title, :string
    field :body, :string
    field :held_at, :utc_datetime_usec
  end

  @doc """
  Every held notification: a list of `{subscription_id, note, held_at}`,
  each note as `Joseph.Subscriptions.NUT` gives it.
  """
  def list do
    for row <- Repo.all(from h in __MODULE__, order_by: [h.subscription_id, h.held_at]) do
      note = %{
        title: row.title,
        body: row.body,
        group: row.group,
        state: row.state,
        lasting: row.lasting
      }

      {row.subscription_id, note, row.held_at}
    end
  end

  @doc "Records that `note` waits for `subscription_id`, since `at`."
  def put(subscription_id, note, at) do
    at = at |> DateTime.to_unix(:microsecond) |> DateTime.from_unix!(:microsecond)

    Repo.insert!(
      %__MODULE__{
        subscription_id: subscription_id,
        group: note.group,
        state: note.state,
        lasting: note.lasting,
        title: note.title,
        body: note.body,
        held_at: at
      },
      on_conflict: {:replace, [:state, :lasting, :title, :body, :held_at]},
      conflict_target: [:subscription_id, :group]
    )
  end

  @doc "Forgets what waits for `subscription_id` in `group`."
  def delete(subscription_id, group) do
    Repo.delete_all(
      from h in __MODULE__, where: h.subscription_id == ^subscription_id and h.group == ^group
    )
  end

  @doc "Forgets everything that waits for `subscription_id`."
  def delete_all(subscription_id) do
    Repo.delete_all(from h in __MODULE__, where: h.subscription_id == ^subscription_id)
  end
end
