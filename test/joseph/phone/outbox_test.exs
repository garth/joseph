defmodule Joseph.Phone.OutboxTest do
  use Joseph.DataCase

  import Ecto.Query
  import Joseph.DeviceHelpers
  import Joseph.PhoneHelpers

  alias Joseph.Auth
  alias Joseph.Phone
  alias Joseph.Phone.{Key, Notice, Outbox}

  # A logged-in device with an app enrolled, which is sent notifications.
  defp phone(name \\ "Joseph app on Android") do
    device = device(name)
    {public, _private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)
    device
  end

  defp message(tag \\ "message-s-1", body \\ "Done.") do
    %{title: "Joseph", body: body, url: "/", tag: tag, category: "message"}
  end

  defp request(tag \\ "permission-s-7") do
    %{
      title: "builder needs your decision",
      body: "It wants to use Bash.",
      url: "/sessions/s",
      tag: tag,
      category: "permission"
    }
  end

  defp key(device), do: Repo.get_by!(Key, device_id: device.id)

  # What the app's connection is handed, as the socket takes it.
  defp take(device, already \\ [], now \\ DateTime.utc_now()),
    do: Outbox.take(key(device), already, now)

  # Hands everything over and has the app acknowledge it.
  defp deliver(device) do
    for %{id: id} <- take(device), do: Outbox.acked(device.id, id)
  end

  defp rows(device),
    do: Repo.all(from n in Notice, where: n.device_id == ^device.id, order_by: n.id)

  defp age(device, seconds) do
    then = DateTime.add(DateTime.utc_now(), -seconds)
    Repo.update_all(from(n in Notice, where: n.device_id == ^device.id), set: [inserted_at: then])
  end

  @hour 60 * 60
  @day 24 * @hour

  describe "notify/2" do
    test "queues for every app that is sent notifications, and tells its connection" do
      one = phone()
      two = phone("Another phone")
      _browser = device("A browser with no app")
      Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(one.id))

      assert Outbox.notify(message()) == 2
      assert_receive {:phone, :outbox}

      assert [%{type: "notify", tag: "message-s-1", category: "message", title: "Joseph"} = sent] =
               Outbox.pending(one.id)

      assert sent.body == "Done."
      assert sent.url == "/"
      assert is_integer(sent.id)
      assert [%{type: "notify"}] = Outbox.pending(two.id)
    end

    test "passes over an app whose notifications are off, a revoked device and another device" do
      on = phone()
      off = phone("Off")
      gone = phone("Gone")
      :ok = Phone.set_notifications(off, false)
      Auth.revoke_device(gone.id)

      assert Outbox.notify(message()) == 1
      assert Outbox.pending(off.id) == []
      assert Outbox.pending(gone.id) == []

      # Only the device asked for, as a test from the settings is.
      assert Outbox.notify(message("test"), device: on) == 1
      assert Outbox.notify(message("test"), device: off) == 0
    end

    test "passes over a device that was not used for 30 days" do
      almost = phone("Almost")
      gone = phone("Gone")
      almost_unused(almost)
      unused(gone)

      assert Outbox.notify(message()) == 1
      assert [_] = Outbox.pending(almost.id)
      assert rows(gone) == []
    end

    test "leaves out the apps of the devices it is told to" do
      one = phone()
      two = phone("Another phone")

      assert Outbox.notify(message(), devices: [one.id]) == 1
      assert [%{type: "notify"}] = Outbox.pending(one.id)
      assert Outbox.pending(two.id) == []

      assert Outbox.notify(message("message-s-2"), devices: []) == 0
      assert [_only] = Outbox.pending(one.id)
    end

    test "passes over a device that already shows what it is about" do
      device = phone()
      {:ok, _} = JosephWeb.Presence.track_page(device.id, "dashboard")

      assert Outbox.notify(message(), seen_in: ["dashboard"]) == 0
      assert Outbox.notify(request(), seen_in: ["session:s"]) == 1
    end

    test "a later one with the same tag takes the place of one that has not left" do
      device = phone()
      Outbox.notify(message("catch-up", "2 new messages from Joseph."))
      Outbox.notify(message("catch-up", "3 new messages from Joseph."))

      assert [%{body: "3 new messages from Joseph."}] = Outbox.pending(device.id)
    end
  end

  describe "take/3" do
    test "hands over what waits and marks it, and leaves out what the connection has sent" do
      device = phone()
      Outbox.notify(message("message-s-1"))
      Outbox.notify(message("message-s-2"))

      assert [%{id: first, tag: "message-s-1"}, %{id: second, tag: "message-s-2"}] = take(device)
      assert Enum.all?(rows(device), & &1.sent_at)

      # The same connection is not handed them again.
      assert take(device, [first, second]) == []
      # Another connection is, since they were not acknowledged.
      assert [%{id: ^first}, %{id: ^second}] = take(device)
    end

    test "what is acknowledged is not sent again, and its words are dropped" do
      device = phone()
      Outbox.notify(message())
      [%{id: id}] = take(device)

      Outbox.acked(device.id, id)
      assert take(device) == []
      assert [%Notice{payload: nil, tag: "message-s-1", delivered_at: %DateTime{}}] = rows(device)
    end

    test "one the app could not show leaves nothing behind" do
      device = phone()
      Outbox.notify(message())
      [%{id: id}] = take(device)

      Outbox.acked(device.id, id, false)
      assert rows(device) == []
      # There is nothing on the phone to take back.
      assert Outbox.withdraw({:category, "message"}) == 0
    end

    test "an app acknowledges only its own" do
      one = phone()
      two = phone("Another phone")
      Outbox.notify(message())
      [%{id: id}] = Outbox.pending(one.id)

      Outbox.acked(two.id, id)
      assert [%{id: ^id}] = Outbox.pending(one.id)
      assert Outbox.acked(one.id, "12") == :ok
      assert [%{id: ^id}] = Outbox.pending(one.id)
    end

    test "nothing is handed to a connection whose key is no longer the device's" do
      device = phone()
      old = key(device)
      Outbox.notify(message())

      # The key is replaced in the database, as it is a moment before the
      # old connection hears of it.
      {public, _private} = key_pair()
      Repo.update_all(from(k in Key, where: k.id == ^old.id), set: [public_key: public])

      assert Outbox.take(old, []) == []
      assert [%Notice{sent_at: nil}] = rows(device)
      assert [%{tag: "message-s-1"}] = take(device)
    end

    test "nothing is handed over for a device that has been logged out, only in the database" do
      device = phone()
      held = key(device)
      Outbox.notify(message())

      Repo.update_all(from(d in Auth.Device, where: d.id == ^device.id),
        set: [revoked_at: DateTime.utc_now()]
      )

      assert Outbox.take(held, []) == []
    end

    test "a notification written as they were turned off is not handed over" do
      device = phone()
      Outbox.notify(message())
      # Off, without the clearing that goes with it: what a notification
      # that slips in beside the turning off looks like.
      Repo.update_all(from(k in Key, where: k.device_id == ^device.id),
        set: [notifications: false]
      )

      assert take(device) == []
    end

    test "one that has waited more than a day is not sent" do
      device = phone()
      Outbox.notify(message())
      later = DateTime.add(DateTime.utc_now(), 25 * @hour)

      assert take(device, [], later) == []
      assert rows(device) == []
    end
  end

  describe "what is kept" do
    test "a notification that never left goes after a day" do
      device = phone()
      Outbox.notify(message())
      age(device, 23 * @hour)
      Outbox.prune()
      assert [%Notice{payload: %{}}] = rows(device)

      age(device, 25 * @hour)
      Outbox.prune()
      assert rows(device) == []
    end

    test "one that left and was never acknowledged keeps its row for a withdrawal, and not its words" do
      device = phone()
      Outbox.notify(request())
      [%{id: id}] = take(device)
      age(device, 25 * @hour)

      Outbox.prune()
      assert [%Notice{id: ^id, payload: nil, tag: "permission-s-7"}] = rows(device)
      # It is not sent again, being a day old.
      assert take(device) == []

      # It may be on the phone, so deciding the request still clears it.
      assert Outbox.withdraw({:tag, "permission-s-7"}) == 1
      assert [%{type: "dismiss", tag: "permission-s-7"}] = take(device)
    end

    test "everything goes after a week" do
      device = phone()
      Outbox.notify(message())
      deliver(device)
      Outbox.notify(request())
      deliver(device)
      Outbox.withdraw({:tag, "permission-s-7"})
      assert [_delivered, _dismissal] = rows(device)

      age(device, 6 * @day)
      Outbox.prune()
      assert [_, _] = rows(device)

      age(device, 8 * @day)
      Outbox.prune()
      assert rows(device) == []
    end

    test "the next notification deletes what has waited too long, with no app connecting" do
      lost = phone("A phone that never comes back")
      Outbox.notify(message("message-s-1", "Words that should not wait for ever."))
      age(lost, 25 * @hour)

      Outbox.notify(message("message-s-2"))
      assert [%Notice{tag: "message-s-2"}] = rows(lost)
    end

    test "logging the device out deletes what waited for its app, words and all" do
      device = phone()
      other = phone("Another phone")
      Outbox.notify(message("message-s-1", "Not for a phone that is gone."))
      Outbox.notify(request())
      [%{id: id} | _] = take(device)
      Outbox.acked(device.id, id)

      Auth.revoke_device(device.id)

      assert rows(device) == []
      assert length(rows(other)) == 2

      # Nothing is queued for it afterwards, by a notification or a withdrawal.
      assert Outbox.notify(message("message-s-3")) == 1
      assert Outbox.withdraw({:category, "message"}) == 0
      assert rows(device) == []
    end

    test "rows of a device with no key left are deleted" do
      device = phone()
      Outbox.notify(message())
      Repo.delete_all(from k in Key, where: k.device_id == ^device.id)

      Outbox.prune()
      assert rows(device) == []
    end

    test "forgetting the app's key forgets what was queued for it" do
      device = phone()
      Outbox.notify(message())
      Phone.forget(device)
      assert rows(device) == []
    end
  end

  describe "a new key for the device" do
    test "is not handed what waited for the old one, and keeps the user's choice" do
      device = phone()
      :ok = Phone.set_notifications(device, false)
      :ok = Phone.set_notifications(device, true)
      Outbox.notify(message("message-s-1", "For the holder of the old key."))

      {public, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, public)
      assert rows(device) == []
      assert Phone.status(device.id).notifications == true

      # Turned off, they stay off through a new key.
      :ok = Phone.set_notifications(device, false)
      {again, _private} = key_pair()
      {:ok, _key} = Phone.enrol(device, again)
      assert Phone.status(device.id).notifications == false
      assert Outbox.notify(message()) == 0
    end

    test "the same key given again changes nothing" do
      device = phone()
      Outbox.notify(message())
      {:ok, _key} = Phone.enrol(device, key(device).public_key)
      assert [%Notice{}] = rows(device)
    end
  end

  describe "withdraw/1" do
    test "one that never left is deleted, and nothing is sent about it" do
      device = phone()
      Outbox.notify(request())

      assert Outbox.withdraw({:tag, "permission-s-7"}) == 0
      assert rows(device) == []
    end

    test "one that left is taken back with a dismissal, which goes once acknowledged" do
      device = phone()
      Outbox.notify(request())
      deliver(device)

      Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(device.id))
      assert Outbox.withdraw({:tag, "permission-s-7"}) == 1
      assert_receive {:phone, :outbox}

      assert [%{type: "dismiss", tag: "permission-s-7", category: nil, id: dismissal}] =
               take(device)

      Outbox.acked(device.id, dismissal)
      assert rows(device) == []

      # There is nothing left to take back.
      assert Outbox.withdraw({:tag, "permission-s-7"}) == 0
    end

    test "one sent and not yet acknowledged may be on the phone, so it is dismissed too" do
      device = phone()
      Outbox.notify(request())
      [_sent] = take(device)

      assert Outbox.withdraw({:tag, "permission-s-7"}) == 1
      assert [%{type: "dismiss", tag: "permission-s-7"}] = take(device)
    end

    test "taken back before it is handed over, it is never handed over" do
      device = phone()
      Outbox.notify(request())
      assert Outbox.withdraw({:tag, "permission-s-7"}) == 0

      # The connection that was about to send it finds nothing: marking
      # and reading are one step, so it cannot send what is gone.
      assert take(device) == []
    end

    test "a category takes back every one of its kind, and leaves the others" do
      device = phone()
      other = phone("Another phone")
      Outbox.notify(message("message-s-1"))
      Outbox.notify(message("catch-up"))
      Outbox.notify(request())
      deliver(device)

      # The other phone was never connected: its copies have not left.
      assert Outbox.withdraw({:category, "message"}) == 1

      assert [%{type: "dismiss", category: "message", tag: nil}] = Outbox.pending(device.id)
      assert [%{type: "notify", tag: "permission-s-7"}] = Outbox.pending(other.id)
      assert [%Notice{tag: "permission-s-7"}, %Notice{kind: "dismiss"}] = rows(device)
    end
  end

  describe "turning notifications off" do
    test "drops what waited and has the app clear what it was sent" do
      device = phone()
      Outbox.notify(message("message-s-1"))
      deliver(device)
      Outbox.notify(message("message-s-2", "Still waiting."))

      Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(device.id))
      :ok = Phone.set_notifications(device, false)
      assert_receive {:phone, :outbox}
      assert Phone.status(device.id).notifications == false

      # One word clears them all, and it is handed over though
      # notifications are now off.
      assert [%{type: "dismiss", all: true, id: id}] = take(device)
      Outbox.acked(device.id, id)
      assert rows(device) == []
    end

    test "with nothing sent, there is nothing to clear" do
      device = phone()
      Outbox.notify(message())
      :ok = Phone.set_notifications(device, false)
      assert rows(device) == []

      assert Phone.set_notifications(device("No app"), true) == {:error, :not_enrolled}
    end
  end

  describe "Joseph.Push" do
    test "notify/2 counts the apps with the browsers, and withdraw/1 reaches the apps" do
      device = phone()

      assert Joseph.Push.notify(message(), seen_in: ["dashboard"]) == 1
      deliver(device)

      assert Joseph.Push.withdraw({:category, "message"}) == 1
      assert [%{type: "dismiss"}] = Outbox.pending(device.id)
    end

    test "a browser's push that raises or is refused does not cost the app its notification" do
      device = phone()
      browser = device("A browser")

      # A subscription whose key cannot be read makes the browsers' part
      # raise.
      Repo.insert!(%Joseph.Push.Subscription{
        device_id: browser.id,
        endpoint: "https://push.example/send/broken",
        p256dh: "not base64url!",
        auth: "nor this"
      })

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Joseph.Push.notify(message()) == 1
        end)

      assert log =~ "Push not sent"
      assert [%{type: "notify", tag: "message-s-1"}] = Outbox.pending(device.id)
    end

    test "the app's notification is written before the browsers' push services are waited for" do
      device = phone()
      browser = device("A browser")
      {p256dh, _} = :crypto.generate_key(:ecdh, :prime256v1)
      test = self()

      Repo.insert!(%Joseph.Push.Subscription{
        device_id: browser.id,
        endpoint: "https://push.example/send/slow",
        p256dh: Base.url_encode64(p256dh, padding: false),
        auth: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      })

      # The push service answers only once it has seen what the app has.
      Req.Test.stub(Joseph.Push, fn conn ->
        send(test, {:waiting_at_push, Outbox.pending(device.id)})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      assert Joseph.Push.notify(message()) == 2
      assert_receive {:waiting_at_push, [%{type: "notify", tag: "message-s-1"}]}
    end
  end
end
