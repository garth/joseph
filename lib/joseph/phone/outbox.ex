defmodule Joseph.Phone.Outbox do
  @moduledoc """
  Notifications for the Android apps (`Joseph.Phone`), which reach them
  over their own connections and not through a push service.

  A phone is not always connected: the tailnet may be down, or the phone
  asleep. So a notification is first written here and then offered to the
  app's connection (`JosephWeb.AppSocket`), which sends what `take/2`
  hands it. The app answers each with an `ack` (`acked/3`). What has not
  been acknowledged is sent again on the next connection, so a
  notification arrives at least once, and the app shows a number once.
  One that has waited longer than a day is not sent any more: news that
  old is better read in the conversation.

  Unlike Web Push, the server can take a notification back
  (`withdraw/1`): when the conversation is read on any device, and when
  a request has been decided. One that never left is deleted. For one
  that did, or may have, a `dismiss` is queued, which the app answers by
  clearing it from the phone. Turning an app's notifications off takes
  back all of its own in the same way (`silence/1`).

  `take/2` is one statement that marks rows as sent and returns them, so
  a row is either withdrawn before it leaves, and never sent, or marked
  first, and then dismissed. It hands rows only to the connection of the
  key that is the device's now, and notifications only while they are on
  for that app.

  What is kept, and for how long:

    * A notification's words are masked before they come here
      (`Joseph.Push.Notifier`) and are deleted when the app acknowledges
      them, or after a day, whichever comes first.
    * A row that never left goes after a day. One that left keeps its tag
      and category for a week, for a withdrawal to find, and then goes.
    * Everything of a device goes when the device is logged out
      (`Joseph.Auth.revoke_device/1`), when its app's key is forgotten or
      replaced, and when no key of a device that can still log in is left
      for it.

  `prune/1` does the timed part. It runs with every `notify/2`,
  `withdraw/1` and `take/2`, and the notifier runs it every hour, so the
  words of a phone that never comes back do not wait for the next
  notification to be deleted.
  """

  import Ecto.Query

  alias Joseph.Auth.Device
  alias Joseph.Phone
  alias Joseph.Phone.{Key, Notice}
  alias Joseph.Repo

  # How long an undelivered notification is worth delivering, and how
  # long its words are kept.
  @pending_seconds 24 * 60 * 60
  # How long one that left can still be taken back, and how long the
  # word to take one back is kept for a phone that does not connect.
  @kept_seconds 7 * 24 * 60 * 60

  @doc """
  Queues `notification` for every app that is sent notifications and is
  still logged in, or only for `opts[:device]`'s, or for every one but
  those of `opts[:except]` (a device or a list of them), and offers it
  to their connections. It has a `:title`, a `:tag`, and optionally a
  `:body`, the `:url` to open when it is pressed and a `:category`
  (`"message"`, `"permission"`, `"login"`, `"test"` or `"alert"`, the
  last for a subscription's, `Joseph.Subscriptions.Dispatcher`), which says what
  a withdrawal of a category takes back. An earlier one with the same
  tag that has not left yet is replaced.

  `opts[:seen_in]` lists the views that already show what it is about: a
  device with one of them on screen is passed over, as for Web Push.

  Returns how many apps it was queued for.
  """
  def notify(notification, opts \\ []) do
    seen_in = opts[:seen_in] || []
    payload = Map.take(notification, [:title, :body, :url])
    tag = notification[:tag]
    now = DateTime.utc_now()
    prune(now)

    except = opts[:except] |> List.wrap() |> Enum.map(& &1.id)

    devices =
      opts[:device]
      |> notified()
      |> Enum.reject(&(&1 in except))
      |> Enum.reject(&JosephWeb.Presence.looking_at?(&1, seen_in))

    for device_id <- devices do
      Repo.transaction(fn ->
        if tag do
          Repo.delete_all(
            from n in unsent(),
              where: n.device_id == ^device_id and n.kind == "notify" and n.tag == ^tag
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
  defp notified(only) do
    query = from k in active(), where: k.notifications, select: k.device_id

    query =
      case only do
        %Device{id: id} -> where(query, [k], k.device_id == ^id)
        nil -> query
      end

    Repo.all(query)
  end

  # The keys of devices that can still log in.
  defp active do
    from k in Key, join: d in Device, on: d.id == k.device_id, where: is_nil(d.revoked_at)
  end

  # Rows that have not been put on any connection.
  defp unsent, do: from(n in Notice, where: is_nil(n.sent_at) and is_nil(n.delivered_at))

  @doc """
  Takes notifications back from every app: the one with a tag
  (`{:tag, tag}`) or all of a category (`{:category, category}`). One
  that has not left the server is deleted. Where one has, a `dismiss` is
  queued for that app and offered to its connection.

  Returns how many apps were sent a `dismiss`.
  """
  def withdraw(target) do
    now = DateTime.utc_now()
    prune(now)
    match = matching(target)

    {:ok, devices} =
      Repo.transaction(fn ->
        Repo.delete_all(from n in match, where: is_nil(n.sent_at) and is_nil(n.delivered_at))
        devices = Repo.all(from n in match, distinct: true, select: n.device_id)
        Repo.delete_all(match)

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
  Takes back everything the app on `device_id` was sent and drops what
  waits for it, as when its notifications are turned off. If anything
  left the server, one `dismiss` for all of it is queued: a `dismiss`
  with neither tag nor category.
  """
  def silence(device_id) do
    now = DateTime.utc_now()
    mine = from n in Notice, where: n.device_id == ^device_id

    {:ok, left?} =
      Repo.transaction(fn ->
        left? =
          Repo.exists?(
            from n in mine,
              where: n.kind == "notify" and (not is_nil(n.sent_at) or not is_nil(n.delivered_at))
          )

        Repo.delete_all(mine)

        if left?,
          do: Repo.insert!(%Notice{device_id: device_id, kind: "dismiss", inserted_at: now})

        left?
      end)

    if left?, do: offer(device_id)
    :ok
  end

  @doc """
  Hands the connection of the app that holds `key` what there is to send
  it now, oldest first, and marks each as sent: the notifications it has
  not acknowledged, unless they have waited more than a day, and the
  dismissals. `already` holds the numbers this connection has sent
  before, which are left out. Each is the message as it goes on the
  connection.

  Nothing is handed over unless `key` is still its device's key and the
  device can still log in, and no notification unless they are on for
  the app. So a connection made with a key that has just been replaced
  gets nothing meant for the new one.
  """
  def take(%Key{device_id: device_id, public_key: public_key}, already, now \\ DateTime.utc_now()) do
    prune(now)
    fresh = DateTime.add(now, -@pending_seconds)
    current = from k in active(), where: k.public_key == ^public_key, select: k.device_id
    notifying = from k in current, where: k.notifications

    query =
      from n in Notice,
        where:
          n.device_id == ^device_id and is_nil(n.delivered_at) and
            n.id not in ^Enum.to_list(already),
        where:
          (n.kind == "dismiss" and n.device_id in subquery(current)) or
            (n.kind == "notify" and n.inserted_at > ^fresh and
               n.device_id in subquery(notifying)),
        select: n

    # One statement: a row is marked as it is read, so a withdrawal comes
    # either wholly before it, and the row is gone, or wholly after, and
    # finds it marked.
    {_count, rows} = Repo.update_all(query, set: [sent_at: now])

    rows |> Enum.sort_by(& &1.id) |> Enum.map(&message/1)
  end

  @doc """
  What waits for the app on `device_id`, oldest first, as `take/3` would
  send it, without marking anything as sent: for the settings and for
  tests to look at.
  """
  def pending(device_id) do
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

  defp message(%Notice{kind: "dismiss", tag: nil, category: nil} = notice),
    do: %{type: "dismiss", id: notice.id, all: true}

  defp message(%Notice{kind: "dismiss"} = notice),
    do: %{type: "dismiss", id: notice.id, tag: notice.tag, category: notice.category}

  @doc """
  The app on `device_id` says it has the one numbered `id`. A
  notification's words are dropped and the row kept for a withdrawal to
  find, unless the app says it did not show it (`shown?` false, as when
  Android does not let it): then there is nothing to take back and the
  row goes. A dismissal has done its work and goes.
  """
  def acked(device_id, id, shown? \\ true)

  def acked(device_id, id, shown?) when is_integer(id) do
    mine = from n in Notice, where: n.device_id == ^device_id and n.id == ^id

    if shown? do
      Repo.delete_all(from n in mine, where: n.kind == "dismiss")

      Repo.update_all(from(n in mine, where: n.kind == "notify"),
        set: [delivered_at: DateTime.utc_now(), payload: nil]
      )
    else
      Repo.delete_all(mine)
    end

    :ok
  end

  def acked(_device_id, _id, _shown?), do: :ok

  @doc """
  Forgets everything queued for the app on `device_id`, with no word to
  the app: as when the device is logged out, or its key forgotten or
  replaced, and the app clears what it shows itself.
  """
  def clear(device_id) do
    Repo.delete_all(from n in Notice, where: n.device_id == ^device_id)
    :ok
  end

  @doc """
  Deletes what has been kept long enough (see the moduledoc), and
  everything of a device that has no key of a device that can still log
  in. Returns `:ok`.
  """
  def prune(now \\ DateTime.utc_now()) do
    stale = DateTime.add(now, -@pending_seconds)
    old = DateTime.add(now, -@kept_seconds)

    Repo.delete_all(
      from n in Notice,
        where:
          n.inserted_at < ^old or
            (n.kind == "notify" and is_nil(n.sent_at) and is_nil(n.delivered_at) and
               n.inserted_at < ^stale) or
            n.device_id not in subquery(from k in active(), select: k.device_id)
    )

    # One that left and was never acknowledged may be on the phone, so
    # its row stays for a withdrawal to find. Its words do not.
    Repo.update_all(
      from(n in Notice,
        where: n.kind == "notify" and not is_nil(n.payload) and n.inserted_at < ^stale
      ),
      set: [payload: nil]
    )

    :ok
  end

  # Tells the app's connection, if it has one, that there is something
  # to send.
  defp offer(device_id) do
    Phoenix.PubSub.broadcast(Joseph.PubSub, Phone.device_topic(device_id), {:phone, :outbox})
  end
end
