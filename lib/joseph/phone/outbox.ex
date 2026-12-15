defmodule Joseph.Phone.Outbox do
  @moduledoc """
  Notifications for the Android apps (`Joseph.Phone`), which reach them
  over their own connections and not through a push service.

  A phone is not always connected: the tailnet may be down, or the phone
  asleep. So a notification is first written here and then offered to the
  app's connection (`JosephWeb.AppSocket`), which sends what `pending/1`
  lists and tells `sent/1`. The app answers each with an `ack`
  (`acked/2`). What has not been acknowledged is sent again on the next
  connection, so a notification arrives at least once, and the app shows
  one tag once. One that has waited longer than a day is dropped: news
  that old is better read in the conversation.

  Unlike Web Push, the server can take a notification back
  (`withdraw/1`): when the conversation is read on any device, and when
  a request has been decided. One that never left is deleted. For one
  that did, or may have, a `dismiss` is queued, which the app answers by
  clearing it from the phone.

  A notification's words are masked before they come here
  (`Joseph.Push.Notifier`) and are kept only until the app acknowledges
  them. After that the row holds its tag and category alone, for a
  withdrawal to find, and goes after a week.
  """

  import Ecto.Query

  alias Joseph.Auth.Device
  alias Joseph.Phone
  alias Joseph.Phone.{Key, Notice}
  alias Joseph.Repo

  # How long an undelivered notification is worth delivering.
  @pending_seconds 24 * 60 * 60
  # How long a delivered one can still be taken back, and how long the
  # word to take one back is kept for a phone that does not connect.
  @kept_seconds 7 * 24 * 60 * 60

  @doc """
  Queues `notification` for every app that is sent notifications and is
  still logged in, or only for `opts[:device]`'s, and offers it to their
  connections. It has a `:title`, a `:tag`, and optionally a `:body`, the
  `:url` to open when it is pressed and a `:category` (`"message"`,
  `"permission"` or `"test"`), which says what a withdrawal of a category
  takes back. An earlier one with the same tag that has not left yet is
  replaced.

  `opts[:seen_in]` lists the views that already show what it is about: a
  device with one of them on screen is passed over, as for Web Push.

  Returns how many apps it was queued for.
  """
  def notify(notification, opts \\ []) do
    seen_in = opts[:seen_in] || []
    payload = Map.take(notification, [:title, :body, :url])
    tag = notification[:tag]
    now = DateTime.utc_now()

    devices =
      opts[:device]
      |> devices()
      |> Enum.reject(&JosephWeb.Presence.looking_at?(&1, seen_in))

    for device_id <- devices do
      Repo.transaction(fn ->
        if tag do
          Repo.delete_all(
            from n in Notice,
              where:
                n.device_id == ^device_id and n.kind == "notify" and n.tag == ^tag and
                  is_nil(n.sent_at)
          )
        end

        Repo.insert!(%Notice{
          device_id: device_id,
          kind: "notify",
          tag: tag,
          category: notification[:category],
          payload: payload,
          inserted_at: now
        })
      end)

      offer(device_id)
    end

    length(devices)
  end

  # The devices whose apps are sent notifications: all of them, or the
  # one given if it is among them.
  defp devices(only) do
    query =
      from k in Key,
        join: d in Device,
        on: d.id == k.device_id,
        where: k.notifications and is_nil(d.revoked_at),
        select: k.device_id

    query =
      case only do
        %Device{id: id} -> where(query, [k], k.device_id == ^id)
        nil -> query
      end

    Repo.all(query)
  end

  @doc """
  Takes notifications back from every app: the one with a tag
  (`{:tag, tag}`) or all of a category (`{:category, category}`). One
  that has not left the server is deleted. Where one has, a `dismiss` is
  queued for that app and offered to its connection.

  Returns how many apps were sent a `dismiss`.
  """
  def withdraw(target) do
    match = matching(target)

    {:ok, devices} =
      Repo.transaction(fn ->
        Repo.delete_all(from n in match, where: is_nil(n.sent_at) and is_nil(n.delivered_at))
        devices = Repo.all(from n in match, distinct: true, select: n.device_id)

        Repo.delete_all(match)

        now = DateTime.utc_now()

        for device_id <- devices do
          Repo.insert!(dismissal(target, device_id, now))
        end

        devices
      end)

    Enum.each(devices, &offer/1)
    length(devices)
  end

  defp matching({:tag, tag}) when is_binary(tag),
    do: from(n in Notice, where: n.kind == "notify" and n.tag == ^tag)

  defp matching({:category, category}) when is_binary(category),
    do: from(n in Notice, where: n.kind == "notify" and n.category == ^category)

  defp dismissal({:tag, tag}, device_id, now),
    do: %Notice{device_id: device_id, kind: "dismiss", tag: tag, inserted_at: now}

  defp dismissal({:category, category}, device_id, now),
    do: %Notice{device_id: device_id, kind: "dismiss", category: category, inserted_at: now}

  @doc """
  What there is to send to the app on `device_id`, oldest first: the
  notifications it has not acknowledged, unless they have waited too
  long, and the dismissals. Each is the message as it goes on the
  connection.
  """
  def pending(device_id, now \\ DateTime.utc_now()) do
    prune(now)

    Repo.all(
      from n in Notice,
        where: n.device_id == ^device_id and is_nil(n.delivered_at),
        order_by: n.id
    )
    |> Enum.map(&message/1)
  end

  defp message(%Notice{kind: "notify"} = notice) do
    payload = notice.payload || %{}

    %{
      type: "notify",
      id: notice.id,
      tag: notice.tag,
      category: notice.category,
      title: payload["title"] || payload[:title],
      body: payload["body"] || payload[:body],
      url: payload["url"] || payload[:url]
    }
  end

  defp message(%Notice{kind: "dismiss"} = notice),
    do: %{type: "dismiss", id: notice.id, tag: notice.tag, category: notice.category}

  @doc "Notes that these, by their numbers, have been put on a connection."
  def sent(ids) when is_list(ids) do
    Repo.update_all(from(n in Notice, where: n.id in ^ids and is_nil(n.sent_at)),
      set: [sent_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc """
  The app on `device_id` says it has the one numbered `id`. A
  notification's words are dropped and the row kept for a withdrawal to
  find. A dismissal has done its work and goes.
  """
  def acked(device_id, id) when is_integer(id) do
    now = DateTime.utc_now()
    mine = from n in Notice, where: n.device_id == ^device_id and n.id == ^id

    Repo.delete_all(from n in mine, where: n.kind == "dismiss")

    Repo.update_all(from(n in mine, where: n.kind == "notify"),
      set: [delivered_at: now, payload: nil]
    )

    :ok
  end

  def acked(_device_id, _id), do: :ok

  @doc "Forgets everything queued for the app on `device_id`, as when its notifications are turned off."
  def clear(device_id) do
    Repo.delete_all(from n in Notice, where: n.device_id == ^device_id)
    :ok
  end

  defp prune(now) do
    stale = DateTime.add(now, -@pending_seconds)
    old = DateTime.add(now, -@kept_seconds)

    Repo.delete_all(
      from n in Notice,
        where:
          (n.kind == "notify" and is_nil(n.delivered_at) and n.inserted_at < ^stale) or
            n.inserted_at < ^old
    )
  end

  # Tells the app's connection, if it has one, that there is something
  # to send.
  defp offer(device_id) do
    Phoenix.PubSub.broadcast(Joseph.PubSub, Phone.device_topic(device_id), {:phone, :outbox})
  end
end
