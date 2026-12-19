defmodule Joseph.Subscriptions.ConnectionTest do
  # The dispatcher keeps what the user was told in the database.
  use Joseph.DataCase

  import ExUnit.CaptureLog

  alias Joseph.FakeMqttBroker, as: Broker
  alias Joseph.Schedules.Store
  alias Joseph.Subscriptions.{Connection, Dispatcher, LogFilter, Subscription}

  @ups "home/storage/alerts/ups"
  @password "s3cr-etpa-sswo-rd42"

  setup do
    dir = Path.join(System.tmp_dir!(), "subs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    write_subscription(dir, @ups)

    password_file = Path.join(dir, ".password")
    File.write!(password_file, @password <> "\n")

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

    {listen, port} = Broker.start()

    opts = [
      name: nil,
      url: "mqtt://127.0.0.1:#{port}",
      username: "joseph",
      password_file: password_file,
      client_id: "joseph-test-#{System.unique_integer([:positive])}",
      backoff: [min_interval: 10, max_interval: 50],
      restart_after: 50
    ]

    %{listen: listen, opts: opts, dir: dir, store: store, topic: topic}
  end

  defp write_subscription(dir, filter) do
    File.write!(
      Path.join(dir, "ups.md"),
      "---\ntopic: \"#{filter}\"\naction: notify\nformat: nut\n---\n"
    )
  end

  # The server's two processes, as the application starts them.
  defp start_server(%{store: store, topic: topic, opts: opts}) do
    test = self()

    dispatcher =
      start_supervised!(
        {Dispatcher,
         name: nil,
         store: store,
         topic: topic,
         allowed: ["home/#"],
         notify: &send(test, {:notified, &1}),
         release: false},
        id: :dispatcher
      )

    start_supervised!({Connection, Keyword.put(opts, :dispatcher, dispatcher)}, id: :connection)
  end

  defp stop_server do
    stop_supervised!(:connection)
    stop_supervised!(:dispatcher)
  end

  defp connected(listen) do
    {:ok, socket} = Broker.accept(listen)
    {connect, filters} = Broker.handshake(socket)
    {socket, connect, filters}
  end

  test "connects, subscribes and hands over what arrives", %{listen: listen} = context do
    start_server(context)
    {socket, connect, filters} = connected(listen)

    assert connect.user_name == "joseph"
    assert connect.password == @password
    assert connect.clean_session
    assert filters == [@ups]

    Broker.publish(socket, @ups, "onbatt status=OB charge=100 runtime=13800")
    assert_receive {:notified, %{title: "UPS on battery", body: body}}
    assert body == "About 3 h 50 min left, battery at 100%."
  end

  test "a retained message sent again after a restart of the server tells nothing",
       %{listen: listen} = context do
    start_server(context)
    {socket, _, _} = connected(listen)
    Broker.publish(socket, @ups, "onbatt status=OB charge=100 runtime=13800", true)
    assert_receive {:notified, %{title: "UPS on battery"}}

    stop_server()
    :gen_tcp.close(socket)

    # The server is back, and the broker sends its retained copy at the
    # subscribe, as Mosquitto does.
    start_server(context)
    {socket, _, [@ups]} = connected(listen)
    Broker.publish(socket, @ups, "onbatt status=OB charge=100 runtime=13800", true)
    Broker.publish(socket, @ups, "online status=OL charge=96")
    assert_receive {:notified, %{title: "UPS back on mains"}}
    refute_received {:notified, _}
  end

  test "connects again when the broker goes, and a replay tells nothing",
       %{listen: listen} = context do
    log =
      capture_log(fn ->
        start_server(context)
        {socket, _, _} = connected(listen)
        Broker.publish(socket, @ups, "onbatt status=OB charge=100 runtime=13800")
        assert_receive {:notified, %{title: "UPS on battery"}}
        :gen_tcp.close(socket)

        {socket, _, _} = connected(listen)
        Broker.publish(socket, @ups, "onbatt status=OB charge=100 runtime=13800")
        Broker.publish(socket, @ups, "online status=OL charge=96")
        assert_receive {:notified, %{title: "UPS back on mains"}}
        refute_received {:notified, _}
      end)

    refute log =~ @password
  end

  test "a refused login is tried again, and the password is never logged",
       %{listen: listen} = context do
    log =
      capture_log(fn ->
        start_server(context)
        {:ok, socket} = Broker.accept(listen)
        Broker.handshake(socket, {:refused, :not_authorized})
        {socket, _, _} = connected(listen)
        Broker.publish(socket, @ups, "onbatt status=OB")
        assert_receive {:notified, %{title: "UPS on battery"}}
      end)

    assert log =~ "not_authorized"
    refute log =~ @password
  end

  test "starts again with the new filters when a subscription changes",
       %{listen: listen, dir: dir, store: store} = context do
    start_server(context)
    {_socket, _, [@ups]} = connected(listen)

    write_subscription(dir, "home/+/alerts/ups")
    Store.reload(store)

    {socket, _, filters} = connected(listen)
    assert filters == ["home/+/alerts/ups"]
    Broker.publish(socket, @ups, "onbatt status=OB")
    assert_receive {:notified, %{title: "UPS on battery"}}
  end

  test "with no subscription in use it does not connect, and does when one comes",
       %{listen: listen, dir: dir, store: store} = context do
    File.rm!(Path.join(dir, "ups.md"))
    Store.reload(store)
    connection = start_server(context)
    assert {:error, :timeout} = Broker.accept(listen, 200)
    assert Connection.status(connection) == :idle

    write_subscription(dir, @ups)
    Store.reload(store)
    assert {_socket, _, [@ups]} = connected(listen)
  end

  test "refuses a broker that is not on this machine", context do
    log =
      capture_log(fn ->
        context = put_in(context.opts[:url], "mqtt://192.0.2.1:1883")
        connection = start_server(context)
        assert Connection.status(connection) == {:error, :not_local}
      end)

    assert log =~ "192.0.2.1 is not this machine"
  end

  test "the log filter hides the password in errors and plain messages" do
    LogFilter.hide(@password)

    log =
      capture_log(fn ->
        require Logger
        Logger.error("crashed with state %{password: #{inspect(@password)}}")
        Logger.warning("plain " <> @password)
        :logger.error(%{state: %{password: @password}})
      end)

    refute log =~ @password
    assert log =~ "[MQTT password]"
  end
end
