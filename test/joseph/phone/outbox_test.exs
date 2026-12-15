defmodule Joseph.Phone.OutboxTest do
  use Joseph.DataCase

  import Ecto.Query
  import Joseph.PhoneHelpers

  alias Joseph.Auth
  alias Joseph.Phone
  alias Joseph.Phone.{Notice, Outbox}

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

  defp rows(device),
    do: Repo.all(from n in Notice, where: n.device_id == ^device.id, order_by: n.id)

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

    test "turning notifications off drops what was waiting" do
      device = phone()
      Outbox.notify(message())
      :ok = Phone.set_notifications(device, false)
      assert rows(device) == []
      assert Phone.status(device.id).notifications == false

      assert Phone.set_notifications(device("No app"), true) == {:error, :not_enrolled}
    end
  end

  describe "delivery" do
    test "what is acknowledged is not sent again, and its words are dropped" do
      device = phone()
      Outbox.notify(message())
      [%{id: id}] = Outbox.pending(device.id)
      Outbox.sent([id])

      # Sent, and not yet acknowledged: it goes again on the next connection.
      assert [%{id: ^id}] = Outbox.pending(device.id)

      Outbox.acked(device.id, id)
      assert Outbox.pending(device.id) == []
      assert [%Notice{payload: nil, tag: "message-s-1", delivered_at: %DateTime{}}] = rows(device)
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

    test "one that has waited more than a day is dropped, and what is kept goes after a week" do
      device = phone()
      Outbox.notify(message("message-s-1"))
      Outbox.notify(message("message-s-2"))
      [%{id: first}, %{id: second}] = Outbox.pending(device.id)
      Outbox.sent([second])
      Outbox.acked(device.id, second)

      later = DateTime.add(DateTime.utc_now(), 25 * 60 * 60)
      assert Outbox.pending(device.id, later) == []
      # The delivered one is still there for a withdrawal to find.
      assert [%Notice{id: ^second}] = rows(device)
      refute Repo.get(Notice, first)

      much_later = DateTime.add(DateTime.utc_now(), 8 * 24 * 60 * 60)
      Outbox.pending(device.id, much_later)
      assert rows(device) == []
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
      [%{id: id}] = Outbox.pending(device.id)
      Outbox.sent([id])
      Outbox.acked(device.id, id)

      Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(device.id))
      assert Outbox.withdraw({:tag, "permission-s-7"}) == 1
      assert_receive {:phone, :outbox}

      assert [%{type: "dismiss", tag: "permission-s-7", category: nil, id: dismissal}] =
               Outbox.pending(device.id)

      Outbox.sent([dismissal])
      Outbox.acked(device.id, dismissal)
      assert rows(device) == []

      # There is nothing left to take back.
      assert Outbox.withdraw({:tag, "permission-s-7"}) == 0
    end

    test "one sent and not yet acknowledged may be on the phone, so it is dismissed too" do
      device = phone()
      Outbox.notify(request())
      [%{id: id}] = Outbox.pending(device.id)
      Outbox.sent([id])

      assert Outbox.withdraw({:tag, "permission-s-7"}) == 1
      assert [%{type: "dismiss", tag: "permission-s-7"}] = Outbox.pending(device.id)
    end

    test "a category takes back every one of its kind, and leaves the others" do
      device = phone()
      other = phone("Another phone")
      Outbox.notify(message("message-s-1"))
      Outbox.notify(message("catch-up"))
      Outbox.notify(request())

      for %{id: id} <- Outbox.pending(device.id) do
        Outbox.sent([id])
        Outbox.acked(device.id, id)
      end

      # The other phone was never connected: its copies have not left.
      assert Outbox.withdraw({:category, "message"}) == 1

      assert [%{type: "dismiss", category: "message", tag: nil}] = Outbox.pending(device.id)
      assert [%{type: "notify", tag: "permission-s-7"}] = Outbox.pending(other.id)
      assert [%Notice{tag: "permission-s-7"}, %Notice{kind: "dismiss"}] = rows(device)
    end
  end

  describe "Joseph.Push" do
    test "notify/2 counts the apps with the browsers, and withdraw/1 reaches the apps" do
      device = phone()

      assert Joseph.Push.notify(message(), seen_in: ["dashboard"]) == 1
      [%{id: id}] = Outbox.pending(device.id)
      Outbox.sent([id])
      Outbox.acked(device.id, id)

      assert Joseph.Push.withdraw({:category, "message"}) == 1
      assert [%{type: "dismiss"}] = Outbox.pending(device.id)
    end
  end

  test "forgetting the app's key forgets what was queued for it" do
    device = phone()
    Outbox.notify(message())
    Phone.forget(device)
    assert rows(device) == []
  end
end
