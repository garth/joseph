defmodule Joseph.Subscriptions.StartTaskTest do
  # From the broker to a task: the connection, the dispatcher and the
  # starter as the application starts them, against a broker of the test's
  # own, with the fake harness.
  use Joseph.DataCase

  import Joseph.SessionHelpers

  alias Joseph.FakeMqttBroker, as: Broker
  alias Joseph.Schedules.Store
  alias Joseph.Sessions
  alias Joseph.Subscriptions.{Connection, Dispatcher, LogFilter, Starter, Subscription}
  alias Joseph.Tasks

  @topic "example/scale/kitchen/reading"

  setup do
    stop_sessions_on_exit()
    running_session(%{kind: "coordinator", name: "coordinator"})

    dir = Path.join(System.tmp_dir!(), "subs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    on_exit(&LogFilter.forget/0)

    File.write!(
      Path.join(dir, "scale.md"),
      "---\ntopic: example/scale/+/reading\naction: new-session\nsettle: 1s\n---\nImport the new readings.\n"
    )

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
      client_id: "joseph-test-#{System.unique_integer([:positive])}",
      backoff: [min_interval: 10, max_interval: 50],
      restart_after: 50,
      # For how long after a subscribe a message may be the broker's copy.
      subscribe_window: 300
    ]

    %{listen: listen, opts: opts, store: store, topic: topic}
  end

  defp start_server(%{store: store, topic: topic, opts: opts}) do
    # The file as it stands when a burst ends, from the test's own store.
    current = fn id -> Store.get(store, id) end
    starter = start_supervised!({Starter, name: nil, current: current}, id: :starter)

    dispatcher =
      start_supervised!(
        {Dispatcher,
         name: nil,
         store: store,
         topic: topic,
         allowed: ["example/scale/#"],
         starter: starter,
         release: false},
        id: :dispatcher
      )

    start_supervised!({Connection, Keyword.put(opts, :dispatcher, dispatcher)}, id: :connection)
  end

  defp stop_server do
    stop_supervised!(:connection)
    stop_supervised!(:dispatcher)
    stop_supervised!(:starter)
  end

  defp connected(listen) do
    {:ok, socket} = Broker.accept(listen)
    {_connect, filters} = Broker.handshake(socket)
    assert filters == ["example/scale/+/reading"]
    socket
  end

  defp tasks(count, tries \\ 100) do
    case Tasks.list_tasks() do
      tasks when length(tasks) < count and tries > 0 ->
        Process.sleep(50)
        tasks(count, tries - 1)

      tasks ->
        Enum.sort_by(tasks, & &1.created_at, DateTime)
    end
  end

  defp readings(task) do
    [input] = Sessions.list_inputs(task.id)
    [_, json] = Regex.run(~r/\n~~~~json\n(.*)\n~~~~\n\z/s, input.body)
    for message <- Jason.decode!(json), do: {message["topic"], message["payload"]}
  end

  test "a burst of readings starts one task, and the broker's copy after a restart starts none",
       %{listen: listen} = context do
    start_server(context)
    socket = connected(listen)
    Broker.publish(socket, @topic, ~s({"id": 41, "weight": 80.5}))
    Broker.publish(socket, @topic, ~s({"id": 42, "weight": 80.4}), true)

    assert [task] = tasks(1)
    assert task.origin == "subscription/scale"

    assert readings(task) == [
             {@topic, %{"id" => 41, "weight" => 80.5}},
             {@topic, %{"id" => 42, "weight" => 80.4}}
           ]

    stop_server()
    :gen_tcp.close(socket)

    # The server is back, and the broker sends its retained copy at the
    # subscribe, as Mosquitto does, and then a reading that is new.
    start_server(context)
    socket = connected(listen)
    Broker.publish(socket, @topic, ~s({"id": 42, "weight": 80.4}), true)
    Broker.publish(socket, @topic, ~s({"id": 43, "weight": 80.2}))

    first = task.id
    assert [%{id: ^first}, second] = tasks(2)
    assert readings(second) == [{@topic, %{"id" => 43, "weight" => 80.2}}]

    # Nothing more comes of the copy once the burst has had its time.
    Process.sleep(1_200)
    assert [_first, _second] = Tasks.list_tasks()

    # The same reading again, long after the subscribe, is a reading: the
    # scale shows the same weight twice.
    Broker.publish(socket, @topic, ~s({"id": 43, "weight": 80.2}))
    assert [_first, _second, third] = tasks(3)
    assert readings(third) == [{@topic, %{"id" => 43, "weight" => 80.2}}]
  end

  test "a reading the broker kept while the server was away starts its task",
       %{listen: listen} = context do
    start_server(context)
    socket = connected(listen)
    Broker.publish(socket, @topic, ~s({"id": 41, "weight": 80.5}), true)
    assert [task] = tasks(1)

    stop_server()
    :gen_tcp.close(socket)

    # A reading came while nobody listened, and the broker kept it.
    start_server(context)
    socket = connected(listen)
    Broker.publish(socket, @topic, ~s({"id": 42, "weight": 80.4}), true)

    first = task.id
    assert [%{id: ^first}, second] = tasks(2)
    assert readings(second) == [{@topic, %{"id" => 42, "weight" => 80.4}}]
  end
end
