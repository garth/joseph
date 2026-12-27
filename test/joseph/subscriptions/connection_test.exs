defmodule Joseph.Subscriptions.ConnectionTest do
  # The dispatcher keeps what the user was told in the database.
  use Joseph.DataCase

  import ExUnit.CaptureLog

  require Logger

  alias Joseph.FakeMqttBroker, as: Broker
  alias Joseph.Schedules.Store
  alias Joseph.Subscriptions.{Connection, Dispatcher, LogFilter, Subscription}

  @ups "home/storage/alerts/ups"
  # inspect/1 escapes the quote, the backslash and the #{, so the log
  # filter has to know those forms too.
  @password ~S|s3cr"et\pa#{ss}-rd42|

  setup do
    dir = Path.join(System.tmp_dir!(), "subs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    # The connection installs the log filter; leave none for other tests.
    on_exit(&LogFilter.forget/0)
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

    # The dispatcher writes down that the apps were told after it has told
    # the test. Stopped in the middle of that, it leaves the write undone
    # and can take the test's database connection with it.
    {:ok, supervisor} = ExUnit.fetch_test_supervisor()

    for {:dispatcher, pid, _, _} <- Supervisor.which_children(supervisor),
        do: :sys.get_state(pid)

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

  # tortoise311 handles a refused login itself, without a crash, so this
  # checks its own log line; the crash test below checks the filter.
  test "a refused login is tried again, and its log line holds no password",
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
    refute_password(log)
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

  # The filter goes a moment after the store has been read again.
  defp eventually(fun, tries \\ 250) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp refute_password(log) do
    for form <- LogFilter.forms(@password), do: refute(log =~ form)
  end

  test "when tortoise311 crashes, its report leaves the password out and it starts again",
       %{listen: listen} = context do
    # Elixir's translator prints a crashed process's state only at debug.
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log(fn ->
        start_server(context)
        {:ok, socket} = Broker.accept(listen)
        Broker.answer_wrongly(socket)

        {socket, connect, _} = connected(listen)
        assert connect.password == @password
        Broker.publish(socket, @ups, "onbatt status=OB")
        assert_receive {:notified, %{title: "UPS on battery"}}
      end)

    assert log =~ "The MQTT connection stopped"
    # The crashed process held the password. `Joseph.CrashLog` leaves its
    # state out of the report, before `Joseph.Subscriptions.LogFilter` looks.
    assert log =~ "terminating"
    refute log =~ "State:"
    refute_password(log)
  end

  test "a connection that cannot start keeps one try pending, and waits longer each time",
       %{opts: opts} = context do
    File.rm!(opts[:password_file])
    opts = Keyword.merge(opts, restart_after: 20, max_restart_after: 160)

    log =
      capture_log(fn ->
        connection = start_server(%{context | opts: opts})

        # Every change of filters starts it again at once. Before the fix
        # each failure left a timer of its own behind, and they multiplied.
        for _ <- 1..20, do: send(connection, {:subscription_filters, [@ups]})
        :sys.get_state(connection)
        assert %{retry: {_timer, _token}, retry_in: 160} = :sys.get_state(connection)

        Logger.warning("WINDOW")
        Process.sleep(500)
        Logger.warning("END")
      end)

    window = log |> String.split("WINDOW") |> List.last() |> String.split("END") |> hd()
    tries = window |> String.split("Could not start the MQTT connection") |> length()
    # 500 ms at 160 ms a try is three or four tries.
    assert tries - 1 <= 5
    assert log =~ "the password file"
  end

  test "connects to a broker on a Unix socket", context do
    path = Path.join(System.tmp_dir!(), "mq-#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> File.rm(path) end)
    listen = Broker.start_unix(path)

    start_server(put_in(context.opts[:url], "unix://" <> path))
    {socket, connect, [@ups]} = connected(listen)
    assert connect.password == @password
    Broker.publish(socket, @ups, "onbatt status=OB")
    assert_receive {:notified, %{title: "UPS on battery"}}
  end

  test "refuses an address that holds a password, and does not log it", context do
    log =
      capture_log(fn ->
        context = put_in(context.opts[:url], "mqtt://joseph:hunter2@127.0.0.1:1883")
        connection = start_server(context)
        assert Connection.status(connection) == {:error, :bad_url}

        context = put_in(context.opts[:url], "mqtts://joseph:hunter3@127.0.0.1:8883")
        stop_server()
        connection = start_server(context)
        assert Connection.status(connection) == {:error, :bad_url}
      end)

    assert log =~ "holds a user or password"
    refute log =~ "hunter2"
    refute log =~ "hunter3"
  end

  # tortoise311 reads a publish with no payload as nil. Before the fix the
  # dispatcher called byte_size(nil), crashed, and took the connection
  # down with it (rest_for_one), over and over while the message stayed.
  test "an empty message crashes nothing, and what follows is told",
       %{listen: listen} = context do
    connection = start_server(context)
    {socket, _, _} = connected(listen)
    dispatcher = :sys.get_state(connection).dispatcher
    Process.monitor(dispatcher)
    Process.monitor(connection)

    log =
      capture_log(fn ->
        Broker.publish(socket, @ups, "")
        Broker.publish(socket, @ups, "onbatt status=OB")
        assert_receive {:notified, %{title: "UPS on battery"}}
      end)

    assert log =~ "could not be read as nut"

    refute_received {:DOWN, _, :process, _, _}
    assert Connection.status(connection) == :connected
    # Still the first connection: nothing made it connect again.
    assert {:error, :timeout} = Broker.accept(listen, 100)
  end

  test "a message over the size limit is dropped before the dispatcher",
       %{listen: listen} = context do
    start_server(context)
    {socket, _, _} = connected(listen)

    log =
      capture_log(fn ->
        Broker.publish(socket, @ups, "onbatt " <> String.duplicate("x", 70_000))
        Broker.publish(socket, @ups, "online status=OL")
        assert_receive {:notified, %{title: "UPS back on mains"}}
      end)

    assert log =~ "larger than 64 KB"
    refute_received {:notified, _}
  end

  test "connects to a broker on IPv6's loopback", context do
    case :gen_tcp.listen(0, [:inet6, ip: {0, 0, 0, 0, 0, 0, 0, 1}]) do
      {:ok, probe} ->
        :gen_tcp.close(probe)
        {listen, port} = Broker.start({0, 0, 0, 0, 0, 0, 0, 1})
        start_server(put_in(context.opts[:url], "mqtt://[::1]:#{port}"))
        {socket, _, [@ups]} = connected(listen)
        Broker.publish(socket, @ups, "onbatt status=OB")
        assert_receive {:notified, %{title: "UPS on battery"}}

      {:error, _} ->
        IO.puts("Skipped: this machine has no IPv6 loopback")
    end
  end

  test "a password file without a username is refused", context do
    log =
      capture_log(fn ->
        connection = start_server(put_in(context.opts[:username], nil))
        assert Connection.status(connection) == {:error, :bad_login}
      end)

    assert log =~ "without a username"
    refute_password(log)
  end

  test "only one line ending is taken off the password",
       %{listen: listen, opts: opts} = context do
    File.write!(opts[:password_file], "  pass word \t\r\n")
    start_server(context)
    {_socket, connect, _} = connected(listen)
    assert connect.password == "  pass word \t"
  end

  test "the log filter keeps no copy of the password, and goes when nothing is subscribed",
       %{listen: listen, dir: dir, store: store} = context do
    context = put_in(context.opts[:forget_after], 20)
    start_server(context)
    connected(listen)

    %{filters: filters} = :logger.get_primary_config()
    {_id, {_fun, config}} = Enum.find(filters, &(elem(&1, 0) == :joseph_mqtt_password))
    assert Map.keys(config) == [:pattern]
    refute inspect(config, limit: :infinity, printable_limit: :infinity) =~ "pa#"

    File.rm!(Path.join(dir, "ups.md"))
    Store.reload(store)

    assert eventually(fn ->
             :logger.get_primary_config().filters
             |> Enum.all?(&(elem(&1, 0) != :joseph_mqtt_password))
           end)
  end
end
