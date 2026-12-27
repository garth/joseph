defmodule Joseph.Subscriptions.Start do
  @moduledoc """
  What each burst of messages did for a subscription that starts tasks
  (`Joseph.Subscriptions.Starter`), for a week. `result` is `starting`
  (written before the task is asked for, and left so only if the server
  stopped in the middle), the policy's decision (`started`, `queued`, or
  `joined` when the brief went to the task already at work in the
  workspace), `failed`, with the `error`, or
  `limited` (the hour's `rate` was reached and the messages were
  dropped).

  The rows are the count of the hour, which so survives a restart, and
  the newest is the subscription's state as `Joseph.Subscriptions.overview/0`
  gives it.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Subscriptions.Seen

  @kept_days 7

  schema "subscription_starts" do
    field :subscription_id, :string
    field :at, :utc_datetime_usec
    field :result, :string
    field :messages, :integer
    field :session_id, :binary_id
    field :error, :string
  end

  @doc "The newest row of `subscription_id`, or `nil`."
  def last(subscription_id) do
    Repo.one(
      from s in __MODULE__,
        where: s.subscription_id == ^subscription_id,
        order_by: [desc: s.id],
        limit: 1
    )
  end

  @doc "How many times `subscription_id` asked for a task after `since`, whatever came of it."
  def count_since(subscription_id, since) do
    Repo.aggregate(
      from(s in __MODULE__,
        where: s.subscription_id == ^subscription_id and s.at > ^since and s.result != "limited"
      ),
      :count
    )
  end

  @doc """
  Records, in one transaction, that `subscription_id` acts on the
  messages with `digests` at `at`, and the start that is about to be
  asked for. Returns the row; raises when the database cannot answer.
  """
  def begin(subscription_id, digests, at) do
    {:ok, start} =
      Repo.transaction(fn ->
        Seen.put(subscription_id, digests, at)
        Repo.delete_all(from s in __MODULE__, where: s.at < ^DateTime.add(at, -@kept_days, :day))
        put(subscription_id, "starting", Enum.count(digests), at)
      end)

    start
  end

  @doc "Records a burst of `messages` that did `result` without a task being asked for."
  def put(subscription_id, result, messages, at) do
    Repo.insert!(%__MODULE__{
      subscription_id: subscription_id,
      at: at,
      result: result,
      messages: messages
    })
  end

  @doc "Records what came of `start`."
  def finish(%__MODULE__{} = start, changes) do
    start |> Ecto.Changeset.change(changes) |> Repo.update!()
  end
end
