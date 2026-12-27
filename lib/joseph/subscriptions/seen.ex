defmodule Joseph.Subscriptions.Seen do
  @moduledoc """
  The messages a subscription has started a task for, each as the hash
  of its topic and payload. `Joseph.Subscriptions.Starter` asks before
  it takes a message, so that one the broker sends again (its retained
  copy, sent at every subscribe, or one replayed after a reconnect or a
  restart of the server) starts nothing a second time.

  A row is kept for #{30} days after the message last came, and each
  time it comes again counts, so a retained message stays known for as
  long as the broker keeps sending it.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Joseph.Repo

  @kept_days 30
  @primary_key false

  schema "subscription_seen" do
    field :subscription_id, :string, primary_key: true
    field :digest, :string, primary_key: true
    field :seen_at, :utc_datetime_usec
  end

  @doc "The hash that stands for a message."
  def digest(topic, payload) do
    :sha256 |> :crypto.hash([topic, 0, payload]) |> Base.encode16(case: :lower)
  end

  @doc "Whether `subscription_id` has acted on `digest`; notes that it came again at `at`."
  def known?(subscription_id, digest, at) do
    query =
      from s in __MODULE__, where: s.subscription_id == ^subscription_id and s.digest == ^digest

    {count, _} = Repo.update_all(query, set: [seen_at: at])
    count > 0
  end

  @doc "Records that `subscription_id` acts on `digests` at `at`, and forgets old rows."
  def put(subscription_id, digests, at) do
    Repo.delete_all(from s in __MODULE__, where: s.seen_at < ^DateTime.add(at, -@kept_days, :day))

    rows =
      for digest <- digests, do: %{subscription_id: subscription_id, digest: digest, seen_at: at}

    Repo.insert_all(__MODULE__, rows,
      on_conflict: {:replace, [:seen_at]},
      conflict_target: [:subscription_id, :digest]
    )
  end
end
