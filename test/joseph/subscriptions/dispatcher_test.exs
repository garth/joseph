defmodule Joseph.Subscriptions.DispatcherTest do
  # The dispatcher keeps what the user was told in the database.
  use Joseph.DataCase

  import ExUnit.CaptureLog

  alias Joseph.Schedules.Store
  alias Joseph.Repo
  alias Joseph.Subscriptions.{Dispatcher, Held, Sent, Subscription, Told}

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
           # The test stands for the starter, and gets what would be cast to it.
           starter: test,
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
    assert note.tag == Dispatcher.tag("ups", @ups, "power")
    assert note.tag =~ ~r"\Asubscription/ups/[0-9a-f]{8}/power\z"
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

  # A subscription that starts a task: the starter gathers its messages.
  @tag subscription:
         "---\ntopic: example/scale/+/reading\naction: new-session\nsettle: 20s\n---\nImport the readings.\n"
  @tag allowed: ["example/scale/#"]
  test "a message for a subscription that starts a task goes to the starter", %{dispatcher: d} do
    deliver(d, "80.5", @t0, topic: "example/scale/kitchen/reading")

    assert_received {:"$gen_cast", {:deliver, sub, message, @t0}}
    assert %Subscription{id: "ups", action: "new-session", settle: 20} = sub
    assert message == %{topic: "example/scale/kitchen/reading", payload: "80.5"}
    refute_received {:notified, _}
    assert Repo.aggregate(Sent, :count) == 0

    # What the handler says of when the message came goes with it.
    marked = %{topic: "example/scale/kitchen/reading", payload: "80.5", after_subscribe: true}
    Dispatcher.deliver(d, marked, @t0)
    :sys.get_state(d)
    assert_received {:"$gen_cast", {:deliver, _sub, ^marked, @t0}}

    # An empty payload clears a retained message, and starts nothing.
    deliver(d, "", @t0, topic: "example/scale/kitchen/reading")
    refute_received {:"$gen_cast", _}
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
    comms = Dispatcher.tag("ups", @ups, "comms")
    assert_received {:notified, %{title: "UPS not answering", tag: ^comms}}
    deliver(d, "online status=OL charge=99", DateTime.add(@t0, 240))
    refute_received {:notified, _}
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
    power = Dispatcher.tag("ups", @ups, "power")
    too = Dispatcher.tag("ups-too", @ups, "power")
    assert_received {:notified, %{tag: ^power}}
    assert_received {:notified, %{tag: ^too}}
    assert Dispatcher.filters(d) == ["home/+/alerts/ups", @ups]
  end

  test "a state is never told again, however long ago it was", %{dispatcher: d} do
    deliver(d, "online status=OL charge=100", @t0)
    assert_received {:notified, %{title: "UPS back on mains"}}

    # NUT repeats some events while they last; a repeat a week on, or the
    # retained copy at a reconnect, tells nothing.
    deliver(d, "replbatt status=OL RB", @t0)
    assert_received {:notified, %{title: "UPS battery needs replacing"}}
    deliver(d, "replbatt status=OL RB", DateTime.add(@t0, 8 * 24 * 3600))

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
    power = Dispatcher.tag("ups", @ups, "power")
    too = Dispatcher.tag("ups-too", @ups, "power")
    assert_received {:notified, %{tag: ^power}}
    assert_received {:notified, %{tag: ^too}}
    assert_received {:notified, _third}
    refute_received {:notified, _}
  end

  @tag subscription:
         "---\ntopic: home/storage/alerts/ups\naction: notify\nformat: nut\nrate: 1/h\n---\n"
  test "words it does not know wait as one group, however many there are", %{dispatcher: d} do
    deliver(d, "onbatt status=OB", @t0)
    assert_received {:notified, _}

    for n <- 1..20, do: deliver(d, "#{String.duplicate("x", n)} status=OL", DateTime.add(@t0, n))

    assert Map.keys(:sys.get_state(d).held["ups"]) == [{@ups, "unknown"}]
    last = String.duplicate("x", 20)
    assert [{"ups", @ups, %{group: "unknown", state: ^last}, _at}] = Held.list()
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

    b_comms = Dispatcher.tag("b", "home/b", "comms")
    a_power = Dispatcher.tag("ups", "home/a", "power")
    assert_receive {:notified, %{tag: ^b_comms}}, 500
    refute_received {:notified, _}
    assert_receive {:notified, %{tag: ^a_power, title: "UPS back on mains"}}, 1000
  end

  @wild "---\ntopic: home/+/alerts/ups\naction: notify\nformat: nut\n---\n"
  @hourly "---\ntopic: home/storage/alerts/ups\naction: notify\nformat: nut\nrate: 1/h\n---\n"

  test "a payload that is empty or not text is dropped, and the next is told", %{dispatcher: d} do
    capture_log(fn ->
      deliver(d, nil, @t0)
      deliver(d, "", @t0)
      deliver(d, 42, @t0)
    end)

    deliver(d, "onbatt status=OB", @t0)
    assert_received {:notified, %{title: "UPS on battery"}}
  end

  test "what is told and the notification are written before the apps are given it",
       %{store: store, topic: topic} do
    stop_supervised!(:dispatcher)
    test = self()

    d =
      start_dispatcher(store, topic, [@ups],
        notify: fn note ->
          send(test, {:notified, note, Repo.all(Told), Repo.all(Sent)})
        end
      )

    deliver(d, "onbatt status=OB", @t0)
    assert_received {:notified, note, [told], [sent]}
    assert {told.topic, told.group, told.state} == {@ups, "power", "onbatt"}
    assert sent.tag == note.tag
    assert sent.apps_at == nil

    # Marked as given once the outbox has it; the courier does the browsers.
    assert [%Sent{apps_at: %DateTime{}, browsers_at: nil}] = Repo.all(Sent)
  end

  defp failing_notify(test) do
    {:ok, flag} = Agent.start_link(fn -> :fail end)

    notify = fn note ->
      if Agent.get(flag, & &1) == :fail, do: raise("the outbox cannot be written")
      send(test, {:notified, note})
    end

    {flag, notify}
  end

  test "what the apps could not be given is given later, in order, and after a restart",
       %{store: store, topic: topic} do
    stop_supervised!(:dispatcher)
    {flag, notify} = failing_notify(self())
    d = start_dispatcher(store, topic, [@ups], notify: notify)

    log =
      capture_log(fn ->
        deliver(d, "onbatt status=OB", @t0)
        deliver(d, "online status=OL", DateTime.add(@t0, 60))
      end)

    assert log =~ "could not give the apps a notification"
    refute_received {:notified, _}
    # Both are recorded as told, so a replay tells nothing new...
    assert [%{state: "online"}] = Repo.all(Told)
    # ...and both are still to be given to the apps.
    assert [nil, nil] = Repo.all(from s in Sent, order_by: s.id, select: s.apps_at)

    # The server restarts while the outbox still fails, then it works.
    stop_supervised!(:dispatcher)
    {d, _log} = with_log(fn -> start_dispatcher(store, topic, [@ups], notify: notify) end)
    refute_received {:notified, _}
    Agent.update(flag, fn _ -> :ok end)
    Dispatcher.release(d, DateTime.add(@t0, 120))

    # Oldest first, so the outbox ends with the newer state of the tag.
    assert_received {:notified, %{title: "UPS on battery"}}
    assert_received {:notified, %{title: "UPS back on mains"}}
    refute_received {:notified, _}
    assert Repo.all(from s in Sent, where: is_nil(s.apps_at)) == []
  end

  @tag subscription: @hourly
  test "the hour's count survives a restart", %{dispatcher: d, store: store, topic: topic} do
    deliver(d, "onbatt status=OB", @t0)
    assert_received {:notified, %{title: "UPS on battery"}}

    stop_supervised!(:dispatcher)
    d = start_dispatcher(store, topic, [@ups])
    deliver(d, "online status=OL", DateTime.add(@t0, 60))
    refute_received {:notified, _}

    Dispatcher.release(d, DateTime.add(@t0, 3599))
    refute_received {:notified, _}
    Dispatcher.release(d, DateTime.add(@t0, 3600))
    assert_received {:notified, %{title: "UPS back on mains"}}
  end

  @tag allowed: ["home/#"]
  @tag dispatcher: [total_rate: 1]
  test "the total's count survives a restart too",
       %{dispatcher: d, dir: dir, store: store, topic: topic} do
    deliver(d, "onbatt status=OB", @t0)
    assert_received {:notified, %{title: "UPS on battery"}}

    add_subscription(
      dir,
      store,
      "other",
      "---\ntopic: home/other\naction: notify\nformat: nut\n---\n"
    )

    stop_supervised!(:dispatcher)
    d = start_dispatcher(store, topic, ["home/#"], total_rate: 1)
    deliver(d, "onbatt status=OB", DateTime.add(@t0, 60), topic: "home/other")
    refute_received {:notified, _}
  end

  @tag allowed: ["home/#"]
  @tag subscription: @wild
  test "each topic has states of its own, after a restart too",
       %{dispatcher: d, store: store, topic: topic} do
    a = "home/a/alerts/ups"
    b = "home/b/alerts/ups"
    deliver(d, "onbatt status=OB", @t0, topic: a)
    deliver(d, "onbatt status=OB", @t0, topic: b)

    tag_a = Dispatcher.tag("ups", a, "power")
    tag_b = Dispatcher.tag("ups", b, "power")
    assert tag_a != tag_b
    assert_received {:notified, %{tag: ^tag_a}}
    assert_received {:notified, %{tag: ^tag_b}}

    # A goes back on mains: B's state is not touched by it.
    deliver(d, "online status=OL", DateTime.add(@t0, 60), topic: a)
    assert_received {:notified, %{tag: ^tag_a, title: "UPS back on mains"}}

    stop_supervised!(:dispatcher)
    d = start_dispatcher(store, topic, ["home/#"])
    deliver(d, "online status=OL", DateTime.add(@t0, 120), topic: a)
    deliver(d, "onbatt status=OB", DateTime.add(@t0, 120), topic: b)
    refute_received {:notified, _}

    deliver(d, "online status=OL", DateTime.add(@t0, 180), topic: b)
    assert_received {:notified, %{tag: ^tag_b, title: "UPS back on mains"}}
  end

  @tag allowed: ["home/#"]
  @tag subscription:
         "---\ntopic: home/+/alerts/ups\naction: notify\nformat: nut\nrate: 100/h\n---\n"
  @tag dispatcher: [max_rate: 100, total_rate: 100]
  test "a subscription follows a limited number of topics", %{dispatcher: d} do
    log =
      capture_log(fn ->
        for n <- 1..18, do: deliver(d, "onbatt", @t0, topic: "home/#{n}/alerts/ups")
      end)

    for _ <- 1..16, do: assert_received({:notified, _})
    refute_received {:notified, _}
    assert log =~ "already follows 16 topics"
  end

  @tag allowed: ["home/#"]
  @tag subscription:
         "---\ntopic: home/+/alerts/ups\naction: notify\nformat: nut\nrate: 1/h\n---\n"
  test "what waits from a topic the file no longer has is dropped",
       %{dispatcher: d, dir: dir, store: store} do
    a = "home/a/alerts/ups"
    deliver(d, "onbatt status=OB", @t0, topic: a)
    deliver(d, "online status=OL", DateTime.add(@t0, 60), topic: a)
    assert_received {:notified, _}
    assert [{"ups", ^a, _note, _at}] = Held.list()

    add_subscription(
      dir,
      store,
      "ups",
      "---\ntopic: home/b/alerts/ups\naction: notify\nformat: nut\nrate: 1/h\n---\n"
    )

    Dispatcher.filters(d)
    assert Held.list() == []
    assert :sys.get_state(d).held == %{}

    Dispatcher.release(d, DateTime.add(@t0, 3600))
    refute_received {:notified, _}
  end

  defp away(table), do: Repo.query!("ALTER TABLE #{table} RENAME TO #{table}_away")
  defp back(table), do: Repo.query!("ALTER TABLE #{table}_away RENAME TO #{table}")

  for table <- ~w(subscription_states subscription_sent) do
    test "nothing is sent while #{table} cannot be written, and it is sent once it can",
         %{dispatcher: d} do
      away(unquote(table))

      log = capture_log(fn -> deliver(d, "onbatt status=OB", @t0) end)
      assert log =~ "Subscriptions could not"
      refute_received {:notified, _}
      assert Map.has_key?(:sys.get_state(d).held, "ups")

      back(unquote(table))
      Dispatcher.release(d, DateTime.add(@t0, 30))
      assert_received {:notified, %{title: "UPS on battery"}}
      Dispatcher.release(d, DateTime.add(@t0, 60))
      refute_received {:notified, _}
      assert [%{state: "onbatt"}] = Repo.all(Told)
    end
  end

  test "what waits cannot be read at start: it is read later, and nothing is forgotten",
       %{store: store, topic: topic} do
    Held.put(
      "ups",
      @ups,
      %{group: "power", state: "onbatt", title: "UPS on battery", body: ""},
      @t0
    )

    stop_supervised!(:dispatcher)
    away("subscription_held")
    {d, log} = with_log(fn -> start_dispatcher(store, topic, [@ups]) end)
    assert log =~ "could not read what waits"
    refute_received {:notified, _}

    back("subscription_held")
    Dispatcher.release(d, DateTime.add(@t0, 60))
    assert_received {:notified, %{title: "UPS on battery"}}
  end

  @tag subscription: @hourly
  test "what waits is kept while the file is wrong, and sent once it is mended",
       %{dispatcher: d, dir: dir, store: store} do
    deliver(d, "onbatt status=OB", @t0)
    deliver(d, "online status=OL", DateTime.add(@t0, 60))
    assert_received {:notified, _}
    assert [_] = Held.list()

    capture_log(fn ->
      add_subscription(
        dir,
        store,
        "ups",
        "---\ntopic: #{@ups}\naction: notify\nformat: nut\nrate: lots\n---\n"
      )

      Dispatcher.filters(d)
    end)

    assert Dispatcher.filters(d) == []
    assert [_] = Held.list()

    add_subscription(dir, store, "ups", @hourly)
    Dispatcher.filters(d)
    Dispatcher.release(d, DateTime.add(@t0, 3600))
    assert_received {:notified, %{title: "UPS back on mains"}}
    assert Held.list() == []
  end
end
