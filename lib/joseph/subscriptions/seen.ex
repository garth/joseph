defmodule Joseph.Subscriptions.Seen do
  @moduledoc """
  The last message of each topic that a subscription asked for a task
  for, as the hash of its payload. `Joseph.Subscriptions.Starter` reads
  it only for a message that comes right after a subscribe, which is
  when the broker sends its retained copy of each topic again: a copy of
  the message last handled starts nothing a second time, after a
  reconnect or a restart of the server too.

  There is one row for each subscription and topic, written when a task
  is asked for and never when a message is only looked up. A
  subscription keeps the #{200} topics it handled last, so that a filter
  with wildcards cannot make the table grow without end.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Joseph.Repo

  @max_topics 200
  @primary_key false

  schema "subscription_seen" do
    field :subscription_id, :string, primary_key: true
    field :topic, :string, primary_key: true
    field :digest, :string
    field :seen_at, :utc_datetime_usec
  end

  @doc "The hash that stands for a payload."
  def digest(payload) do
    :sha256 |> :crypto.hash(payload) |> Base.encode16(case: :lower)
  end

  @doc "The hash of the last message of `topic` that `subscription_id` handled, or `nil`."
  def last(subscription_id, topic) do
    Repo.one(
      from s in __MODULE__,
        where: s.subscription_id == ^subscription_id and s.topic == ^topic,
        select: s.digest
    )
  end

  @doc """
  Records that `subscription_id` handles, at `at`, messages whose last
  of each topic is in `digests`, a map of topic to hash, and forgets the
  topics beyond the #{@max_topics} it handled last.
  """
  def put(subscription_id, digests, at) do
    rows =
      for {topic, digest} <- digests,
          do: %{subscription_id: subscription_id, topic: topic, digest: digest, seen_at: at}

    Repo.insert_all(__MODULE__, rows,
      on_conflict: {:replace, [:digest, :seen_at]},
      conflict_target: [:subscription_id, :topic]
    )

    older =
      Repo.all(
        from s in __MODULE__,
          where: s.subscription_id == ^subscription_id,
          order_by: [desc: s.seen_at, asc: s.topic],
          offset: ^@max_topics,
          limit: ^@max_topics,
          select: s.topic
      )

    if older != [] do
      Repo.delete_all(
        from s in __MODULE__, where: s.subscription_id == ^subscription_id and s.topic in ^older
      )
    end

    :ok
  end
end
