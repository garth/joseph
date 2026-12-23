defmodule Joseph.Push do
  @moduledoc """
  Notifications to the user's browsers and installed web apps, by Web
  Push.

  A logged-in device can subscribe, which gives the server an address at
  the browser maker's push service and keys to encrypt for that browser.
  `notify/1` sends a message to every subscribed device. The push service
  sees who the message is for and nothing of what it says.

  The server identifies itself to push services with a key pair (VAPID),
  made the first time it is needed and kept in the database, and a contact
  address from `config :joseph, :push_contact`.

  A browser only offers push to a page it loaded securely: over HTTPS, or
  from `localhost`.
  """

  import Ecto.Query

  require Logger

  alias Joseph.Auth.Device
  alias Joseph.Push.{Key, Message, Subscription}
  alias Joseph.Repo

  @doc "The server's public key, in the form a browser's `subscribe` takes."
  def public_key, do: key().public_key

  @doc """
  Records a device's subscription, as the browser's
  `PushSubscription.toJSON()` gives it. The address must be an HTTPS one,
  and the browser's key a point on the curve that can be encrypted for.

  A subscription another device already has is moved to this one only
  when the keys given are its keys: the browser that holds it, logged in
  again under a new device, can give them, and a device that has learnt
  only the address cannot, so it cannot take another's notifications or
  break them with keys of its own.
  """
  def subscribe(%Device{id: device_id}, %{
        "endpoint" => endpoint,
        "keys" => %{"p256dh" => p256dh, "auth" => auth}
      })
      when is_binary(endpoint) and is_binary(p256dh) and is_binary(auth) do
    with %URI{scheme: "https", host: host} when is_binary(host) <- URI.parse(endpoint),
         {:ok, <<_::binary-size(65)>> = point} <- Base.url_decode64(p256dh, padding: false),
         true <- Message.valid_key?(point),
         {:ok, <<_::binary-size(16)>>} <- Base.url_decode64(auth, padding: false) do
      record(%Subscription{device_id: device_id, endpoint: endpoint, p256dh: p256dh, auth: auth})
    else
      _ -> {:error, :invalid_subscription}
    end
  end

  def subscribe(_device, _subscription), do: {:error, :invalid_subscription}

  defp record(%Subscription{} = subscription) do
    Repo.transact(fn ->
      case Repo.get_by(Subscription, endpoint: subscription.endpoint) do
        nil ->
          {:ok, Repo.insert!(subscription)}

        %Subscription{device_id: device_id} = held when device_id == subscription.device_id ->
          held
          |> Ecto.Changeset.change(p256dh: subscription.p256dh, auth: subscription.auth)
          |> Repo.update()

        held ->
          if same_keys?(held, subscription),
            do: held |> Ecto.Changeset.change(device_id: subscription.device_id) |> Repo.update(),
            else: {:error, :invalid_subscription}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :invalid_subscription}
    end
  end

  defp same_keys?(a, b) do
    Plug.Crypto.secure_compare(a.p256dh, b.p256dh) and Plug.Crypto.secure_compare(a.auth, b.auth)
  end

  @doc "Forgets a device's subscriptions."
  def unsubscribe(%Device{id: device_id}) do
    Repo.delete_all(from s in Subscription, where: s.device_id == ^device_id)
    :ok
  end

  def subscribed?(%Device{id: device_id}) do
    Repo.exists?(from s in Subscription, where: s.device_id == ^device_id)
  end

  @doc """
  Sends a notification to every subscribed device that is still logged
  in, or only to `opts[:device]`, or to every one but `opts[:except]` (a
  device or a list of them). `notification` has a `:title`, and
  optionally a `:body`, the `:url` to open when it is pressed, and a
  `:tag` (a later notification with the same tag replaces the earlier
  one).

  `opts[:seen_in]` lists the views that already show what the notification
  is about. A device with one of them on screen is not notified, since
  its user is looking at it (see `JosephWeb.Presence`).

  The Android apps are sent it too, over their own connections and not
  through a push service (`Joseph.Phone.Outbox`), with `:category`
  saying what kind it is.

  The apps come first and the two do not depend on each other: a push
  service that is slow or refuses, or a browser's subscription that
  cannot be read, costs the apps nothing, and the other way round.

  `opts[:logged_in_at]` sends to the browsers of the devices that were
  logged in at that time in place of those logged in now, so that a
  device logged out since is still told. It is for the notice of a new
  login, which a login made by someone else must not be able to keep
  from the user's devices by logging them out first. The apps do not
  take it: an app is reached only while its device is logged in.

  `opts[:retries]` is a list of waits in milliseconds: a push service
  that could not be reached, or answered 429 or 5xx, is tried again
  after each in turn. Without it each is sent once. The apps need none,
  since their outbox keeps a notification until the app has it.

  Returns how many were accepted, by a push service or for an app.
  """
  def notify(notification, opts \\ []) do
    apps = to_apps(notification, opts)
    apps + to_browsers(notification, opts)
  end

  @doc """
  The Android apps' part of `notify/2`: writes the notification to their
  outbox, which is quick and waits on nothing outside the server.
  Returns how many apps it was queued for, 0 when it could not be
  written, which is logged.
  """
  def to_apps(notification, opts \\ []) do
    Joseph.Phone.Outbox.notify(notification, opts)
  rescue
    error ->
      Logger.warning("Notification not queued for the apps: #{Exception.message(error)}")
      0
  end

  @doc """
  The browsers' part of `notify/2`: sends the notification to each
  subscription's push service, one after another, each with a time
  limit. Returns how many were accepted, 0 when it failed before any
  was, which is logged.
  """
  def to_browsers(notification, opts \\ []) do
    web_push(notification, opts)
  rescue
    error ->
      Logger.warning("Push not sent: #{Exception.message(error)}")
      0
  end

  @doc """
  Takes back notifications that no longer matter: the one with a tag
  (`{:tag, tag}`) or all of a category (`{:category, category}`). Only
  the Android apps can be reached this way. A browser's notification
  stays until it is dismissed or a page on that device clears it
  (`clearShown` in `assets/js/notifications.js`): Web Push has no way
  to remove one without showing another.
  """
  def withdraw(target) do
    Joseph.Phone.Outbox.withdraw(target)
  rescue
    error ->
      Logger.warning("Notification not taken back: #{Exception.message(error)}")
      0
  end

  defp web_push(notification, opts) do
    payload = notification |> Map.take([:title, :body, :url, :tag]) |> Jason.encode!()

    query =
      from s in Subscription,
        join: d in Device,
        on: d.id == s.device_id

    query =
      case opts[:logged_in_at] do
        %DateTime{} = at ->
          where(
            query,
            [_s, d],
            d.inserted_at <= ^at and (is_nil(d.revoked_at) or d.revoked_at > ^at)
          )

        nil ->
          where(query, [_s, d], is_nil(d.revoked_at))
      end

    query =
      case opts[:device] do
        %Device{id: id} -> where(query, [s], s.device_id == ^id)
        nil -> query
      end

    query =
      case opts[:except] |> List.wrap() |> Enum.map(& &1.id) do
        [] -> query
        ids -> where(query, [s], s.device_id not in ^ids)
      end

    seen_in = opts[:seen_in] || []

    query
    |> Repo.all()
    |> Enum.reject(&JosephWeb.Presence.looking_at?(&1.device_id, seen_in))
    |> deliver_all(payload, opts[:retries] || [], 0)
  end

  # Sends to each, and again to those whose push service may answer
  # later, for as long as there are waits left.
  defp deliver_all(subscriptions, payload, retries, sent) do
    {sent_now, again} =
      Enum.reduce(subscriptions, {0, []}, fn subscription, {count, again} ->
        case deliver_one(subscription, payload) do
          :ok ->
            {count + 1, again}

          {:error, reason} ->
            if transient?(reason), do: {count, [subscription | again]}, else: {count, again}
        end
      end)

    case {Enum.reverse(again), retries} do
      {[], _} ->
        sent + sent_now

      {again, [wait | later]} ->
        Process.sleep(wait)
        deliver_all(again, payload, later, sent + sent_now)

      {again, []} ->
        Logger.warning("Push not sent to #{length(again)} device(s) after retrying")
        sent + sent_now
    end
  end

  defp transient?(:gone), do: false
  defp transient?(:unsendable), do: false
  defp transient?(status) when is_integer(status), do: status == 429 or status >= 500
  defp transient?(_transport_error), do: true

  # One subscription that cannot be encrypted for or sent to, such as a
  # row from before its key was checked, costs the others nothing.
  defp deliver_one(subscription, payload) do
    deliver(subscription, payload)
  rescue
    error ->
      Logger.warning(
        "Push not sent to one subscription: #{Exception.format_banner(:error, error)}"
      )

      {:error, :unsendable}
  end

  defp deliver(subscription, payload) do
    key = key()
    public = Base.url_decode64!(key.public_key, padding: false)
    private = Base.url_decode64!(key.private_key, padding: false)
    p256dh = Base.url_decode64!(subscription.p256dh, padding: false)
    auth = Base.url_decode64!(subscription.auth, padding: false)

    request =
      [
        url: subscription.endpoint,
        body: Message.encrypt(payload, p256dh, auth),
        headers: [
          {"content-encoding", "aes128gcm"},
          {"content-type", "application/octet-stream"},
          {"ttl", "86400"},
          {"urgency", "high"},
          {"authorization",
           Message.authorization(subscription.endpoint, contact(), public, private)}
        ],
        retry: false,
        receive_timeout: 10_000
      ]
      |> Keyword.merge(Application.get_env(:joseph, :push_req_options, []))

    case Req.post(request) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      # The browser has dropped the subscription.
      {:ok, %Req.Response{status: status}} when status in [404, 410] ->
        Repo.delete(subscription)
        {:error, :gone}

      {:ok, %Req.Response{status: status, body: body}} ->
        Logger.warning("Push refused with status #{status}: #{inspect(body)}")
        {:error, status}

      {:error, reason} ->
        Logger.warning("Push not sent: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp key do
    case Repo.get(Key, 1) do
      %Key{} = key ->
        key

      nil ->
        {public, private} = Message.generate_key()

        Repo.insert!(
          %Key{id: 1, public_key: Message.b64(public), private_key: Message.b64(private)},
          on_conflict: :nothing
        )

        Repo.get!(Key, 1)
    end
  end

  defp contact do
    Application.get_env(:joseph, :push_contact) ||
      "mailto:joseph@" <> JosephWeb.Endpoint.config(:url)[:host]
  end
end
