defmodule Joseph.Subscriptions.Sent do
  @moduledoc """
  The notifications subscriptions have sent, for a day.

  `record/5` writes one together with what the user is now told
  (`Joseph.Subscriptions.Told`), in one transaction: either both are
  written or neither, and nothing goes to a device before they are. The
  row is then marked as each kind of device is given the notification:
  `apps_at` when it is in the Android apps' outbox
  (`Joseph.Phone.Outbox`, which keeps it until the app has it), by
  `Joseph.Subscriptions.Dispatcher`, and `browsers_at` when the push
  services have been tried, by `Joseph.Subscriptions.Courier`. A row the
  server stopped before marking is given out after a restart, so a
  state the user is recorded as told always reaches the devices, at
  least once.

  Both give rows out in the order they were written, one at a time, so
  a newer state of a group never reaches a device before an older one
  and is never replaced by it.

  The times of the rows are also the count of what each subscription
  sent in the last hour, which the dispatcher reads at start, so that a
  restart does not start the hour again. Rows older than a day go, given
  out or not: an alert that old is no news.
  """

  use Ecto.Schema

  import Ecto.Query

  alias Joseph.Repo
  alias Joseph.Subscriptions.Told

  @kept_seconds 24 * 60 * 60

  schema "subscription_sent" do
    field :subscription_id, :string
    field :topic, :string
    field :group, :string
    field :tag, :string
    field :title, :string
    field :body, :string
    field :sent_at, :utc_datetime_usec
    field :apps_at, :utc_datetime_usec
    field :browsers_at, :utc_datetime_usec
  end

  @doc """
  Records, in one transaction, that the user is told `note` (from
  `topic`, with `tag`) at `at`, and the notification to give the
  devices, and forgets rows older than a day. Returns `{:ok, sent}` or
  `{:error, reason}`; raises nothing.
  """
  def record(subscription_id, topic, note, tag, at) do
    at = usec(at)

    Repo.transaction(fn ->
      Told.put(subscription_id, topic, note.group, note.state, at)

      Repo.delete_all(from s in __MODULE__, where: s.sent_at < ^DateTime.add(at, -@kept_seconds))

      Repo.insert!(%__MODULE__{
        subscription_id: subscription_id,
        topic: topic,
        group: note.group,
        tag: tag,
        title: note.title,
        body: note.body,
        sent_at: at
      })
    end)
  rescue
    error -> {:error, error}
  end

  @doc "When each subscription sent, newest first: a map of ID to times. Raises on error."
  def times do
    from(s in __MODULE__,
      order_by: [desc: s.sent_at, desc: s.id],
      select: {s.subscription_id, s.sent_at}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "The rows not yet in the apps' outbox, oldest first."
  def for_apps do
    Repo.all(from s in __MODULE__, where: is_nil(s.apps_at), order_by: s.id)
  end

  @doc "The oldest row the push services have not been given, or `nil`."
  def next_for_browsers do
    Repo.one(from s in __MODULE__, where: is_nil(s.browsers_at), order_by: s.id, limit: 1)
  end

  @doc "Marks `sent` as given to the apps (`:apps_at`) or the browsers (`:browsers_at`)."
  def mark(%__MODULE__{id: id}, field, at \\ DateTime.utc_now())
      when field in [:apps_at, :browsers_at] do
    Repo.update_all(from(s in __MODULE__, where: s.id == ^id), set: [{field, usec(at)}])
  end

  @doc "The notification to give the devices for `sent`."
  def notification(%__MODULE__{} = sent) do
    %{title: sent.title, body: sent.body, url: "/", tag: sent.tag, category: "alert"}
  end

  defp usec(at), do: at |> DateTime.to_unix(:microsecond) |> DateTime.from_unix!(:microsecond)
end
