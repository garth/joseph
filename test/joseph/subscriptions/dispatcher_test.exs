defmodule Joseph.Subscriptions.DispatcherTest do
  # The dispatcher keeps what the user was told in the database.
  use Joseph.DataCase

  import ExUnit.CaptureLog

  alias Joseph.Schedules.Store
  alias Joseph.Subscriptions.{Dispatcher, Held, Subscription}

  @ups "home/storage/alerts/ups"
  @t0 ~U[2026-12-19 12:00:00Z]

  setup context do
    dir = Path.join(System.tmp_dir!(), "subs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    file =
      Map.get(context, :subscription, "---\ntopic: #{@ups}\naction: notify\nformat: nut\n---\n")

    File.write!(Path.join(dir, "ups.md"), file)

    topic = "subs-#{System.unique_integer([:positive])}"

    store =
      start_supervised!(
        {Store,
         name: nil,
         dir: dir,
         topic: topic,
         poll_interval: nil,
         parser: Subscription,
         event: :subscriptions_changed,
         label: "Subscription"},
        id: :store
      )

    opts = Map.get(context, :dispatcher, [])
    dispatcher = start_dispatcher(store, topic, Map.get(context, :allowed, [@ups]), opts)

    %{dir: dir, store: store, dispatcher: dispatcher, topic: topic}
  end

  defp start_dispatcher(store, topic, allowed, opts \\ []) do
    test = self()

    start_supervised!(
      {Dispatcher,
       Keyword.merge(
         [
           name: nil,
           store: store,
           topic: topic,
           allowed: allowed,
           notify: &send(test, {:notified, &1}),
           release: false
         ],
         opts
       )},
      id: :dispatcher
    )
  end

  defp add_subscription(dir, store, name, file) do
    File.write!(Path.join(dir, name <> ".md"), file)
    Store.reload(store)
  end

  defp message(payload, opts) do
    %{topic: Keyword.get(opts, :topic, @ups), payload: payload}
  end

  defp deliver(dispatcher, payload, at, opts \\ []) do
    :ok = Dispatcher.deliver(dispatcher, message(payload, opts), at)
    # A call after the cast, so that the cast has been handled.
    Dispatcher.filters(dispatcher)
  end

  test "a UPS event becomes a notification", %{dispatcher: d} do
    deliver(d, "onbatt status=OB charge=100 runtime=13800", @t0)

    assert_received {:notified, note}
    assert note.title == "UPS on battery"
    assert note.body == "About 3 h 50 min left, battery at 100%."
    assert note.tag == "subscription/ups/power"
    assert note.category == "alert"
    assert note.url == "/"
  end

  test "lists the filters to subscribe to", %{dispatcher: d} do
    assert Dispatcher.filters(d) == [@ups]
  end

  test "a message sent again tells nothing, after a restart too",
       %{dispatcher: d, store: store, topic: topic} do
    deliver(d, "onbatt status=OB charge=100 runtime=13800", @t0)
    assert_received {:notified, %{title: "UPS on battery"}}

    # The broker sends its retained copy again on a reconnect.
    deliver(d, "onbatt status=OB charge=100 runtime=13800", DateTime.add(@t0, 5))
    refute_received {:notified, _}

    # The server restarts: a new dispatcher knows what the user was told.
    stop_supervised!(:dispatcher)
    d = start_dispatcher(store, topic, [@ups])
    deliver(d, "onbatt status=OB charge=100 runtime=13800", DateTime.add(@t0, 60))
    refute_received {:notified, _}

    deliver(d, "online status=OL charge=98", DateTime.add(@t0, 120))
    assert_received {:notified, %{title: "UPS back on mains"}}
  end

  test "a message on a topic no subscription has is dropped", %{dispatcher: d} do
    deliver(d, "onbatt", @t0, topic: "home/storage/alerts/zfs")
    refute_received {:notified, _}
  end

  test "the same state again is not notified twice", %{dispatcher: d} do
    deliver(d, "onbatt status=OB charge=100 runtime=13800", @t0)
    deliver(d, "onbatt status=OB charge=99 runtime=13000", DateTime.add(@t0, 60))
    assert_received {:notified, %{title: "UPS on battery"}}
    refute_received {:notified, _}

    deliver(d, "online status=OL charge=99", DateTime.add(@t0, 120))
    assert_received {:notified, %{title: "UPS back on mains"}}

    # Losing contact is another group: it does not change the power state.
    deliver(d, "commbad status=", DateTime.add(@t0, 180))
    assert_received {:notified, %{title: "UPS not answering", tag: "subscription/ups/comms"}}
    deliver(d, "online status=OL charge=99", DateTime.add(@t0, 240))
    refute_received {:notified, _}
  end

  test "a state that stays is told again after a week", %{dispatcher: d} do
    deliver(d, "replbatt status=OL RB", @t0)
    deliver(d, "replbatt status=OL RB", DateTime.add(@t0, 6 * 24 * 3600))
    assert_received {:notified, %{title: "UPS battery needs replacing"}}
    refute_received {:notified, _}

    deliver(d, "replbatt status=OL RB", DateTime.add(@t0, 7 * 24 * 3600))
    assert_received {:notified, %{title: "UPS battery needs replacing"}}
  end

  @tag subscription:
         "---\ntopic: home/storage/alerts/ups\naction: notify\nformat: nut\nrate: 2/h\n---\n"
  test "over the rate, the latest of each group waits for the hour", %{dispatcher: d} do
    deliver(d, "onbatt status=OB", @t0)
    deliver(d, "online status=OL", DateTime.add(@t0, 60))
    deliver(d, "onbatt status=OB", DateTime.add(@t0, 120))
    deliver(d, "online status=OL charge=90", DateTime.add(@t0, 180))
    deliver(d, "commbad status=", DateTime.add(@t0, 240))

    assert_received {:notified, %{title: "UPS on battery"}}
    assert_received {:notified, %{title: "UPS back on mains"}}
    refute_received {:notified, _}

    # Not yet: the first of the two sent is less than an hour old.
    Dispatcher.release(d, DateTime.add(@t0, 3599))
    refute_received {:notified, _}

    # The power group ended where the user last heard it was, on mains,
    # so only the lost contact is told.
    Dispatcher.release(d, DateTime.add(@t0, 3600))
    assert_received {:notified, %{title: "UPS not answering"}}
    refute_received {:notified, _}
  end

  @tag subscription:
         "---\ntopic: home/storage/alerts/ups\naction: notify\nformat: nut\nrate: 1/h\n---\n"
  test "a held state that differs from the last one told is sent", %{dispatcher: d} do
    deliver(d, "onbatt status=OB", @t0)
    deliver(d, "online status=OL", DateTime.add(@t0, 60))
    deliver(d, "lowbatt status=OB LB", DateTime.add(@t0, 120))
    assert_received {:notified, %{title: "UPS on battery"}}
    refute_received {:notified, _}

    Dispatcher.release(d, DateTime.add(@t0, 3600))
    assert_received {:notified, %{title: "UPS battery low"}}
    refute_received {:notified, _}
  end

  @tag subscription:
         "---\ntopic: home/storage/alerts/ups\naction: notify\nformat: nut\npaused: true\n---\n"
  test "a paused subscription is quiet and subscribes to nothing", %{dispatcher: d} do
    assert Dispatcher.filters(d) == []
    deliver(d, "onbatt status=OB", @t0)
    refute_received {:notified, _}
  end

  @tag allowed: ["home/storage/alerts/zfs"]
  test "a subscription outside the allowed topics is not used", %{dispatcher: d} do
    assert Dispatcher.filters(d) == []
    deliver(d, "onbatt status=OB", @t0)
    refute_received {:notified, _}
  end

  test "a payload over the size limit is dropped", %{dispatcher: d} do
    deliver(d, "onbatt status=OB " <> String.duplicate("x", 70_000), @t0)
    refute_received {:notified, _}
  end

  test "follows the folder: a removed subscription stops", %{
    dispatcher: d,
    dir: dir,
    store: store
  } do
    File.rm!(Path.join(dir, "ups.md"))
    Store.reload(store)
    assert Dispatcher.filters(d) == []
    deliver(d, "onbatt status=OB", @t0)
    refute_received {:notified, _}
  end

  @tag allowed: ["home/#"]
  test "tells whoever asks when the filters change", %{dispatcher: d, dir: dir, store: store} do
    Dispatcher.watch(d)

    File.write!(
      Path.join(dir, "ups.md"),
      "---\ntopic: [#{@ups}, home/+/alerts/ups]\naction: notify\nformat: nut\n---\n"
    )

    Store.reload(store)
    assert_receive {:subscription_filters, filters}
    assert Enum.sort(filters) == ["home/+/alerts/ups", @ups] |> Enum.sort()
  end

  @tag allowed: ["home/#"]
  test "two subscriptions on one topic each notify", %{dispatcher: d, dir: dir, store: store} do
    File.write!(
      Path.join(dir, "ups-too.md"),
      "---\ntopic: home/+/alerts/ups\naction: notify\nformat: nut\n---\n"
    )

    Store.reload(store)
    deliver(d, "onbatt status=OB", @t0)
    assert_received {:notified, %{tag: "subscription/ups/power"}}
    assert_received {:notified, %{tag: "subscription/ups-too/power"}}
    assert Dispatcher.filters(d) == ["home/+/alerts/ups", @ups]
  end

  test "a state that does not last is never told again, however long ago it was",
       %{dispatcher: d} do
    deliver(d, "online status=OL charge=100", @t0)
    assert_received {:notified, %{title: "UPS back on mains"}}

    # The retained copy, sent again at a reconnect eight days on.
    deliver(d, "online status=OL charge=100", DateTime.add(@t0, 8 * 24 * 3600))
    deliver(d, "onbatt status=OB", DateTime.add(@t0, 9 * 24 * 3600))
    deliver(d, "onbatt status=OB", DateTime.add(@t0, 17 * 24 * 3600))
    assert_received {:notified, %{title: "UPS on battery"}}
    refute_received {:notified, _}
  end

  @tag subscription:
         "---\ntopic: home/storage/alerts/ups\naction: notify\nformat: nut\nrate: 100/h\n---\n"
  @tag dispatcher: [max_rate: 2]
  test "a file cannot raise its rate above the server's ceiling", %{store: store, topic: topic} do
    # Started again inside the capture, so that its warning is seen.
    stop_supervised!(:dispatcher)

    log =
      capture_log(fn ->
        d = start_dispatcher(store, topic, [@ups], max_rate: 2)
        deliver(d, "onbatt status=OB", @t0)
        deliver(d, "online status=OL", DateTime.add(@t0, 60))
        deliver(d, "commbad status=", DateTime.add(@t0, 120))
      end)

    assert_received {:notified, %{title: "UPS on battery"}}
    assert_received {:notified, %{title: "UPS back on mains"}}
    refute_received {:notified, _}
    assert log =~ "asks for 100/h; the server allows at most 2/h"
  end

  @tag allowed: ["home/#"]
  @tag dispatcher: [total_rate: 3]
  test "all the subscriptions together stay within the total rate",
       %{dispatcher: d, dir: dir, store: store} do
    add_subscription(
      dir,
      store,
      "ups-too",
      "---\ntopic: home/+/alerts/ups\naction: notify\nformat: nut\n---\n"
    )

    deliver(d, "onbatt status=OB", @t0)
    deliver(d, "online status=OL", DateTime.add(@t0, 60))
    assert_received {:notified, %{tag: "subscription/ups/power"}}
    assert_received {:notified, %{tag: "subscription/ups-too/power"}}
    assert_received {:notified, _third}
    refute_received {:notified, _}
  end

  @tag subscription:
         "---\ntopic: home/storage/alerts/ups\naction: notify\nformat: nut\nrate: 1/h\n---\n"
  test "words it does not know wait as one group, however many there are", %{dispatcher: d} do
    deliver(d, "onbatt status=OB", @t0)
    assert_received {:notified, _}

    for n <- 1..20, do: deliver(d, "#{String.duplicate("x", n)} status=OL", DateTime.add(@t0, n))

    assert Map.keys(:sys.get_state(d).held["ups"]) == ["unknown"]
    last = String.duplicate("x", 20)
    assert [{"ups", %{group: "unknown", state: ^last}, _at}] = Held.list()
  end

  @tag subscription:
         "---\ntopic: home/storage/alerts/ups\naction: notify\nformat: nut\nrate: 1/h\n---\n"
  test "what waits for the rate is sent after a restart, and forgotten with its file",
       %{dispatcher: d, dir: dir, store: store, topic: topic} do
    deliver(d, "onbatt status=OB", @t0)
    deliver(d, "online status=OL", DateTime.add(@t0, 60))
    assert_received {:notified, %{title: "UPS on battery"}}
    refute_received {:notified, _}

    stop_supervised!(:dispatcher)
    d = start_dispatcher(store, topic, [@ups])
    Dispatcher.release(d, DateTime.add(@t0, 3600))
    assert_received {:notified, %{title: "UPS back on mains"}}
    assert Held.list() == []

    deliver(d, "onbatt status=OB", DateTime.add(@t0, 3700))
    assert [_] = Held.list()
    File.rm!(Path.join(dir, "ups.md"))
    Store.reload(store)
    Dispatcher.filters(d)
    assert Held.list() == []
  end

  @tag allowed: ["home/#"]
  @tag subscription: "---\ntopic: home/a\naction: notify\nformat: nut\nrate: 1/h\n---\n"
  @tag dispatcher: [release: true, window: 600]
  test "each subscription is released when its own hour allows",
       %{dispatcher: d, dir: dir, store: store} do
    add_subscription(
      dir,
      store,
      "b",
      "---\ntopic: home/b\naction: notify\nformat: nut\nrate: 2/h\n---\n"
    )

    # The hour is 600 ms here. B sends twice at once, and A once 300 ms
    # later; then each has one more waiting. B's hour frees first.
    now = fn -> DateTime.utc_now() end
    deliver(d, "onbatt", now.(), topic: "home/b")
    deliver(d, "online", now.(), topic: "home/b")
    Process.sleep(300)
    deliver(d, "onbatt", now.(), topic: "home/a")
    deliver(d, "online", now.(), topic: "home/a")
    deliver(d, "commbad", now.(), topic: "home/b")

    for _ <- 1..3, do: assert_received({:notified, _})
    refute_received {:notified, _}

    assert_receive {:notified, %{tag: "subscription/b/comms"}}, 500
    refute_received {:notified, _}
    assert_receive {:notified, %{tag: "subscription/ups/power", title: "UPS back on mains"}}, 1000
  end
end
