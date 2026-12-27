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
  alias Joseph.Push.{Endpoint, Key, Message, Subscription}
  alias Joseph.Repo

  @doc "The server's public key, in the form a browser's `subscribe` takes."
  def public_key, do: key().public_key

  @doc """
  Records a device's subscription, as the browser's
  `PushSubscription.toJSON()` gives it. The address must be one a public
  push service can have (`Joseph.Push.Endpoint`), and the browser's key a
  point on the curve that can be encrypted for.

  A subscription another device already has is moved to this one only
  when the keys given are its keys: the browser that holds it, logged in
  again under a new device, can give them, and a device that has learnt
  only the address cannot, so it cannot take another's notifications or
  break them with keys of its own. The new device takes the older one's
  place among the logins with it (`place_seq`), since it is the same
  browser, and is told of a login made between the two.
  """
  def subscribe(%Device{id: device_id}, %{
        "endpoint" => endpoint,
        "keys" => %{"p256dh" => p256dh, "auth" => auth}
      })
      when is_binary(endpoint) and is_binary(p256dh) and is_binary(auth) do
    with true <- Endpoint.well_formed?(endpoint),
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
            do: take_over(held, subscription.device_id),
            else: {:error, :invalid_subscription}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :invalid_subscription}
    end
  end

  # The new device holds the time the older one was there for: from its
  # place, or its login, until it was logged out (`place_until`). That is
  # one stretch of time, so an older record that held a stretch with a gap
  # after it gives only its own login's. Of two stretches the earlier is
  # kept. The logins the older one was shown are the new one's as well.
  defp take_over(held, device_id) do
    old = Repo.get!(Device, held.device_id)
    new = Repo.get!(Device, device_id)

    from_old =
      if old.place_until,
        do: {old.login_seq, old.revoked_at},
        else: {old.place_seq || old.login_seq, old.revoked_at}

    {place, until} =
      [from_old, {new.place_seq, new.place_until}]
      |> Enum.reject(&match?({nil, _}, &1))
      |> Enum.min_by(&elem(&1, 0), fn -> {nil, nil} end)

    seen = Enum.max([old.logins_seen_seq || 0, new.logins_seen_seq || 0])

    Repo.update_all(from(d in Device, where: d.id == ^device_id),
      set: [place_seq: place, place_until: until, logins_seen_seq: seen]
    )

    held |> Ecto.Changeset.change(device_id: device_id) |> Repo.update()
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
  in, or only to `opts[:device]`. `notification` has a `:title`, and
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

  `opts[:retries]` is a list of waits in milliseconds: a push service
  that could not be reached, or answered 429 or 5xx, is tried again
  after each in turn, and so is a database that did not answer. Without
  it each is sent once. The apps need none, since their outbox keeps a
  notification until the app has it. Before each further try,
  `opts[:wanted]`, a function of no arguments, says whether the
  notification still matters, and a device that now shows one of the
  views in `opts[:seen_in]`, or has been logged out, is left out.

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
      Logger.warning(
        "Notification not queued for the apps: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
      )

      0
  end

  @doc """
  The browsers' part of `notify/2`: sends the notification to each
  subscription's push service, a few at a time, each with a time limit
  for the whole of it. Returns how many were accepted, 0 when it failed
  before any was, which is logged.
  """
  def to_browsers(notification, opts \\ []) do
    notification = encode(notification)
    send_all(:everyone, notification, opts, opts[:retries] || [], 0)
  end

  @doc """
  Tells devices of something they must hear of, a new login
  (`Joseph.Push.Notifier`), and says who was not told. `to` has the ids
  of the devices whose `:apps` to tell, and of those whose `:browsers` to
  tell, which is each of their subscriptions, or of the `:subscriptions`
  themselves, which is how those left are tried again.

  What is returned has `:told`, whether at least one of them has it,
  which is to say that a push service took it or an app's outbox holds
  it. It also has who is left: the `:apps` whose outbox could not be
  written, and the `:subscriptions` whose push service could not be
  reached, answered 429 or 5xx, or did not finish in time. A refusal is
  final, and a device with no app or no subscription is not left. The
  `:browsers` are left only when their subscriptions could not be looked
  up. A subscription is left and not its device: a device can have
  several, and one that took it should not be sent it again, and a
  browser that logs in again takes its subscription to its new device,
  where the next try still finds it.

  The browsers are told even when their device has been logged out since:
  a login someone else made must not be able to keep its notice from the
  user's devices by logging them out first. An app is reached only while
  its device is logged in.
  """
  def tell(notification, to) do
    {apps, queued} = tell_apps(notification, Map.get(to, :apps, []))

    {left, sent} =
      tell_browsers(notification, Map.get(to, :browsers, []), Map.get(to, :subscriptions, []))

    Map.merge(%{apps: apps, told: queued + sent > 0}, left)
  end

  # Each returns those that are left and how many were told.
  defp tell_apps(_notification, []), do: {[], 0}

  defp tell_apps(notification, ids) do
    left_on_failure(ids, "Notification not queued for the apps", fn ->
      {[], Joseph.Phone.Outbox.notify(notification, devices: ids)}
    end)
  end

  defp tell_browsers(_notification, [], []), do: {%{browsers: [], subscriptions: []}, 0}

  defp tell_browsers(notification, devices, ids) do
    left_on_failure(%{browsers: devices, subscriptions: ids}, "Push not sent", fn ->
      {sent, again} =
        from(s in Subscription, where: s.device_id in ^devices or s.id in ^ids)
        |> Repo.all()
        |> deliver_each(encode(notification))

      {%{browsers: [], subscriptions: Enum.map(again, & &1.id)}, sent}
    end)
  end

  @doc """
  The device that holds each of the subscriptions `ids` now, by the
  subscription's id. A browser that logged in again holds its
  subscription under its new device.
  """
  def holders([]), do: %{}

  def holders(ids) do
    Map.new(Repo.all(from s in Subscription, where: s.id in ^ids, select: {s.id, s.device_id}))
  end

  defp left_on_failure(left, what, fun) do
    fun.()
  rescue
    error ->
      Logger.warning("#{what}: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}")
      {left, 0}
  catch
    :exit, reason ->
      Logger.warning("#{what}: #{Joseph.Failure.describe(:exit, reason, __STACKTRACE__)}")
      {left, 0}
  end

  @doc """
  The ids of the devices a notification can reach: those with a push
  subscription, logged out or not, and those whose app is sent
  notifications.
  """
  def reachable do
    browsers = Repo.all(from s in Subscription, select: s.device_id)
    MapSet.new(browsers ++ Joseph.Phone.Outbox.reachable())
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
      Logger.warning(
        "Notification not taken back: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
      )

      0
  end

  defp encode(notification),
    do: notification |> Map.take([:title, :body, :url, :tag]) |> Jason.encode!()

  # Sends to each, and again to those whose push service may answer
  # later, for as long as there are waits left. `left` is `:everyone` or
  # the ids of the subscriptions to send to.
  defp send_all(left, payload, opts, retries, sent) do
    {sent_now, again} = send_once(left, payload, opts)
    sent = sent + sent_now

    case {again, retries} do
      {[], _} ->
        sent

      {again, [wait | later]} ->
        Process.sleep(wait)

        if Keyword.get(opts, :wanted, fn -> true end).(),
          do: send_all(again, payload, opts, later, sent),
          else: sent

      {:everyone, []} ->
        sent

      {again, []} ->
        Logger.warning("Push not sent to #{length(again)} device(s) after retrying")
        sent
    end
  end

  # What raises here is the database, before anything was sent, so all of
  # them are left.
  defp send_once(left, payload, opts) do
    {sent, again} = left |> subscriptions(opts) |> deliver_each(payload)
    {sent, Enum.map(again, & &1.id)}
  rescue
    error ->
      Logger.warning("Push not sent: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}")
      {0, left}
  end

  defp subscriptions(left, opts) do
    query =
      from s in Subscription,
        join: d in Device,
        on: d.id == s.device_id,
        where: is_nil(d.revoked_at)

    query = if left == :everyone, do: query, else: where(query, [s], s.id in ^left)

    query =
      case opts[:device] do
        %Device{id: id} -> where(query, [s], s.device_id == ^id)
        nil -> query
      end

    seen_in = opts[:seen_in] || []

    query
    |> Repo.all()
    |> Enum.reject(&JosephWeb.Presence.looking_at?(&1.device_id, seen_in))
  end

  # The most one send may take, from looking the push service up to the
  # end of its answer, in milliseconds. `:receive_timeout` is only the
  # longest silence, which a service that sends a byte now and then never
  # reaches.
  @send_within 20_000

  # The most of a push service's answer that is kept, to be logged.
  @answer_bytes 1_024

  # Sends to each once, at the same time as far as `Joseph.Push.Slots`
  # allows, so that a push service that hangs holds up none of the
  # others. One that is not done `@send_within` after its slot came is
  # stopped and counts as not reached. Returns how many were accepted,
  # and the subscriptions whose push service may answer later.
  defp deliver_each([], _payload), do: {0, []}

  defp deliver_each(subscriptions, payload) do
    # Read once and here: a database that does not answer is no fault of
    # a subscription, and is tried again.
    key = key()
    within = Application.get_env(:joseph, :push_send_within, @send_within)

    # The tasks only wait for a slot or for their send, which has a time
    # limit of its own, so there need be no more of them than slots.
    results =
      subscriptions
      |> Task.async_stream(
        fn subscription ->
          Joseph.Push.Slots.run(fn -> deliver_one(subscription, payload, key) end, within)
        end,
        max_concurrency: 8,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    {sent, again} =
      subscriptions
      |> Enum.zip(results)
      |> Enum.reduce({0, []}, fn {subscription, result}, {count, again} ->
        case answer(result) do
          :ok ->
            {count + 1, again}

          {:error, reason} ->
            # Done here and not in the task, which may be stopped at any
            # moment.
            if reason == :gone, do: forget(subscription)
            if transient?(reason), do: {count, [subscription | again]}, else: {count, again}
        end
      end)

    {sent, Enum.reverse(again)}
  end

  defp answer({:ok, answer}), do: answer

  defp answer({:exit, reason}) do
    Logger.warning(
      "Push not sent, as its push service did not finish: #{Joseph.Failure.describe(:exit, reason)}"
    )

    {:error, reason}
  end

  # The browser has dropped the subscription. Failing to delete it costs
  # one more refusal next time, and nothing else.
  defp forget(subscription) do
    Repo.delete_all(from s in Subscription, where: s.id == ^subscription.id)
  rescue
    error ->
      Logger.warning(
        "Push subscription not deleted: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
      )
  end

  defp transient?(:gone), do: false
  defp transient?(:unsendable), do: false
  defp transient?(:not_public), do: false
  defp transient?(status) when is_integer(status), do: status == 429 or status >= 500
  defp transient?(_transport_error), do: true

  # One subscription that cannot be encrypted for or sent to, such as a
  # row from before its key was checked, costs the others nothing.
  defp deliver_one(subscription, payload, key) do
    with {:ok, address} <- allowed(subscription),
         do: deliver(subscription, address, payload, key)
  rescue
    error ->
      Logger.warning(
        "Push not sent to one subscription: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
      )

      {:error, :unsendable}
  catch
    # Such as a connection pool that is gone.
    :exit, reason ->
      Logger.warning("Push not sent: #{Joseph.Failure.describe(:exit, reason, __STACKTRACE__)}")
      {:error, reason}
  end

  defp allowed(subscription) do
    with {:error, reason} <- Endpoint.check(subscription.endpoint) do
      Logger.warning(
        "Push not sent to one subscription, whose push service's address " <>
          if(reason in [:not_public, :private_address],
            do: "is not on the public internet",
            else: "could not be looked up: #{Joseph.Failure.name(reason)}"
          )
      )

      {:error, reason}
    end
  end

  # Connects to the address `Joseph.Push.Endpoint.check/1` approved, and
  # not to whatever the name leads to by then. TLS still checks the
  # certificate against the name (Mint's `:hostname`), and the request is
  # addressed to it. The pools Req starts for each name stop when idle.
  defp deliver(subscription, address, payload, key) do
    public = Base.url_decode64!(key.public_key, padding: false)
    private = Base.url_decode64!(key.private_key, padding: false)
    p256dh = Base.url_decode64!(subscription.p256dh, padding: false)
    auth = Base.url_decode64!(subscription.auth, padding: false)
    uri = URI.parse(subscription.endpoint)
    ip = address |> :inet.ntoa() |> to_string()
    v6? = tuple_size(address) == 8

    request =
      [
        url: URI.to_string(%{uri | host: ip}),
        finch: [
          pool_max_idle_time: 60_000,
          conn_opts:
            [hostname: uri.host] ++ if(v6?, do: [transport_opts: [inet6: true]], else: [])
        ],
        body: Message.encrypt(payload, p256dh, auth),
        headers: [
          {"host", uri.host},
          {"content-encoding", "aes128gcm"},
          {"content-type", "application/octet-stream"},
          {"ttl", "86400"},
          {"urgency", "high"},
          {"authorization",
           Message.authorization(subscription.endpoint, contact(), public, private)}
        ],
        retry: false,
        # No push service redirects, and one that did could name an
        # address that was not checked.
        redirect: false,
        receive_timeout: 10_000,
        # Only the start of an answer is kept, however long it is.
        into: &keep_start/2
      ]
      |> Keyword.merge(Application.get_env(:joseph, :push_req_options, []))

    case Req.post(request) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status}} when status in [404, 410] ->
        {:error, :gone}

      {:ok, %Req.Response{status: status, body: body}} ->
        Logger.warning("Push refused with status #{status}#{refusal(body)}")
        {:error, status}

      {:error, reason} ->
        Logger.warning("Push not sent: #{Joseph.Failure.name(reason)}")
        {:error, reason}
    end
  end

  # Apple's and Mozilla's services name the reason in a word. The rest of
  # an answer may quote the request, which carries a signed header.
  defp refusal(body) do
    with {:ok, %{} = answer} <- Jason.decode(body),
         reason when is_binary(reason) <- answer["reason"] || answer["error"],
         true <- reason =~ ~r/\A[A-Za-z ]{1,60}\z/ do
      ": " <> reason
    else
      _ -> ""
    end
  end

  defp keep_start({:data, data}, {request, response}) do
    body = response.body <> binary_part(data, 0, min(byte_size(data), @answer_bytes))
    body = binary_part(body, 0, min(byte_size(body), @answer_bytes))
    response = %{response | body: body}

    if byte_size(body) >= @answer_bytes,
      do: {:halt, {request, response}},
      else: {:cont, {request, response}}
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
