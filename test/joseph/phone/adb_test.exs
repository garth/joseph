defmodule Joseph.Phone.AdbTest do
  use Joseph.DataCase

  import Joseph.DeviceHelpers
  import Joseph.PhoneHelpers

  alias Joseph.Auth
  alias Joseph.MCP.Protocol
  alias Joseph.Phone
  alias Joseph.Phone.Adb

  defp phone(name \\ "Joseph app on Android") do
    device = device(name)
    {public, _private} = key_pair()
    {:ok, key} = Phone.enrol(device, public)
    {device, key}
  end

  defp wireless(port \\ 38_605), do: %{"address" => "100.99.0.5", "port" => port, "kind" => "tls"}

  # A process that stands for the app's connection: it counts as
  # connected, and answers each time it is asked where adb is with the
  # next of `answers` (a report, or `:silent`).
  defp connection(key, answers) do
    test = self()

    pid =
      spawn(fn ->
        Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(key.device_id))
        Phone.connected(key)
        send(test, :connected)
        answer(key.device_id, answers)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive :connected
    pid
  end

  # Makes the phone's last report old enough to be asked for again.
  defp aged(device) do
    import Ecto.Query
    then = DateTime.add(DateTime.utc_now(), -60)
    Repo.update_all(from(k in Phone.Key, where: k.device_id == ^device.id), set: [adb_at: then])
  end

  # Answers each request with a new port, and tells the test of each.
  defp count_asks(device_id, test) do
    receive do
      {:phone, :ask, "adb"} ->
        send(test, :asked)
        Process.sleep(30)
        Adb.report(device_id, wireless(41_233))
        count_asks(device_id, test)
    end
  end

  defp answer(device_id, answers) do
    receive do
      {:phone, :ask, "adb"} ->
        case answers do
          [:silent | rest] ->
            answer(device_id, rest)

          [report | rest] ->
            Adb.report(device_id, report)
            answer(device_id, rest)

          [] ->
            answer(device_id, [])
        end
    end
  end

  describe "tailnet?/1" do
    test "takes addresses in the ranges a tailnet gives" do
      assert Adb.tailnet?("100.99.0.5")
      assert Adb.tailnet?("100.127.255.254")
      assert Adb.tailnet?("fd7a:115c:a1e0::99:5")
      assert Adb.tailnet?("fd7a:115c:a1e0:ab12::1")
    end

    test "takes nothing else" do
      for address <- [
            "100.63.255.255",
            "100.128.0.1",
            "192.0.2.42",
            "127.0.0.1",
            "10.0.0.1",
            "8.8.8.8",
            "::1",
            "fd7a:115c:a1e1::5",
            "fe80::1",
            "joseph.tail.example.com",
            "100.99.0.5:5555",
            "100.99.0.5 ",
            "100.99.5",
            "",
            nil,
            7
          ] do
        refute Adb.tailnet?(address), "#{inspect(address)} was taken"
      end
    end

    test "takes no address written another way than plainly" do
      for address <- [
            # Leading zeros, octal and hexadecimal, which some readers of
            # addresses take for other numbers.
            "100.099.0.5",
            "100.99.0.05",
            "0144.99.0.5",
            "0x64.99.0.5",
            "0x64630005",
            "1684209669",
            "100.99.5",
            # An IPv4 address wrapped in IPv6.
            "::ffff:100.99.0.5",
            "::ffff:6463:5",
            "::100.99.0.5",
            # A zone, which names an interface.
            "fd7a:115c:a1e0::99:5%tun0",
            "fd7a:115c:a1e0::99:5%25tun0",
            "[fd7a:115c:a1e0::99:5]",
            " 100.99.0.5",
            "100.99.0.5\n",
            "100.99.0.5/32"
          ] do
        refute Adb.tailnet?(address), "#{inspect(address)} was taken"
      end
    end

    test "the ranges can be set" do
      before = Application.get_env(:joseph, :phone)
      Application.put_env(:joseph, :phone, tailnet: ["10.9.0.0/16", "not a range", "10.0.0.0/99"])

      on_exit(fn ->
        if before,
          do: Application.put_env(:joseph, :phone, before),
          else: Application.delete_env(:joseph, :phone)
      end)

      assert Adb.tailnet?("10.9.3.4")
      refute Adb.tailnet?("10.10.0.1")
      refute Adb.tailnet?("100.99.0.5")
    end
  end

  describe "whose address it is" do
    alias Joseph.Phone.Tailnet

    defp set(key, value) do
      before = Application.get_env(:joseph, key)
      Application.put_env(:joseph, key, value)

      on_exit(fn ->
        if before == nil,
          do: Application.delete_env(:joseph, key),
          else: Application.put_env(:joseph, key, before)
      end)
    end

    test "only an Android node of the tailnet is the phone" do
      assert Tailnet.phone({100, 99, 0, 5}) == {:ok, "pixel"}
      assert {:ok, "pixel"} = Tailnet.phone(elem(Tailnet.parse("fd7a:115c:a1e0::99:5"), 1))

      # A laptop, an iPhone, an address no node has, and the tailnet's own
      # service address.
      for other <- [{100, 99, 0, 3}, {100, 99, 0, 2}, {100, 99, 0, 99}, {100, 100, 100, 100}] do
        assert Tailnet.phone(other) == {:error, :not_the_phone}
      end
    end

    test "what tailscale prints is read, and this machine is not among its peers" do
      json =
        Jason.encode!(%{
          "Self" => %{"HostName" => "joseph", "OS" => "linux", "TailscaleIPs" => ["100.99.0.1"]},
          "Peer" => %{
            "nodekey:a" => %{
              "HostName" => "Pixel 8 Pro",
              "OS" => "android",
              "TailscaleIPs" => ["100.99.0.5", "fd7a:115c:a1e0::99:5"]
            },
            "nodekey:b" => %{
              "HostName" => "desktop",
              "OS" => "linux",
              "TailscaleIPs" => ["100.99.0.4"]
            }
          }
        })

      assert {:ok, nodes} = Tailnet.read(json)

      assert %{name: "Pixel 8 Pro", os: "android", addresses: [{100, 99, 0, 5}, _v6]} =
               Enum.find(nodes, &(&1.os == "android"))

      refute Enum.any?(nodes, &({100, 99, 0, 1} in &1.addresses))

      assert Tailnet.read(~s({"Self": {}})) == {:ok, []}
      assert Tailnet.read("not json") == :error
      assert Tailnet.read(~s({"BackendState": "Stopped"})) == :error
    end

    test "the server's own address is not the phone's, whatever a report says" do
      {device, _key} = phone()

      # This machine as tailscale shows it: Self, and so in no list of peers.
      set(:tailnet_nodes, fn ->
        Tailnet.read(
          Jason.encode!(%{
            "Self" => %{"HostName" => "joseph", "OS" => "linux", "TailscaleIPs" => ["100.99.0.1"]},
            "Peer" => %{
              "nodekey:a" => %{
                "HostName" => "pixel",
                "OS" => "android",
                "TailscaleIPs" => ["100.99.0.5"]
              }
            }
          })
        )
      end)

      for address <- ["100.99.0.1", "100.100.100.100", "100.99.0.4"] do
        assert Adb.report(device.id, %{"address" => address, "port" => 5555, "kind" => "tcp"}) ==
                 {:error, :not_the_phone}
      end

      assert Phone.status(device.id).adb == nil
    end

    test "when the tailnet cannot be asked, no address is taken" do
      {device, _key} = phone()
      set(:tailnet_nodes, fn -> :error end)

      assert Adb.report(device.id, wireless()) == {:error, :unchecked}
      assert Phone.status(device.id).adb == nil
    end

    test "a tailscale that is not there is the same" do
      {device, _key} = phone()
      Application.delete_env(:joseph, :tailnet_nodes)

      on_exit(fn ->
        Application.put_env(:joseph, :tailnet_nodes, [
          %{name: "pixel", os: "android", addresses: ["100.99.0.5", "fd7a:115c:a1e0::99:5"]},
          %{name: "tablet", os: "android", addresses: ["100.99.0.6"]},
          %{name: "laptop", os: "macOS", addresses: ["100.99.0.3", "fd7a:115c:a1e0::99:3"]},
          %{name: "iphone", os: "iOS", addresses: ["100.99.0.2"]}
        ])
      end)

      set(:phone, tailscale: "/nonexistent/tailscale")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Adb.report(device.id, wireless()) == {:error, :unchecked}
        end)

      assert log =~ "could not be listed"
    end

    test "addresses named in the configuration are the phone's, and nothing else is" do
      {device, _key} = phone()
      set(:phone, addresses: ["100.99.0.9", "not an address"])

      assert Adb.report(device.id, %{"address" => "100.99.0.9", "port" => 5555, "kind" => "tcp"}) ==
               :ok

      assert %{adb: %{address: "100.99.0.9", node: "the phone"}} = Phone.status(device.id)

      # The tailnet's own word no longer counts.
      assert Adb.report(device.id, wireless()) == {:error, :not_the_phone}
    end
  end

  describe "report/2" do
    test "keeps the address, the port and the kind, with the node and the time" do
      {device, _key} = phone()
      Phone.subscribe()

      assert Adb.report(device.id, wireless()) == :ok

      assert %{
               adb: %{
                 address: "100.99.0.5",
                 port: 38_605,
                 kind: "tls",
                 node: "pixel",
                 at: %DateTime{}
               }
             } = Phone.status(device.id)

      device_id = device.id
      assert_receive {:phone_changed, ^device_id}

      assert Adb.report(device.id, %{"address" => "100.99.0.5", "port" => 5555, "kind" => "tcp"}) ==
               :ok

      assert %{adb: %{port: 5555, kind: "tcp"}} = Phone.status(device.id)
    end

    test "what is stored is the address as the server writes it" do
      {device, _key} = phone()

      assert Adb.report(device.id, %{
               "address" => "FD7A:115C:A1E0:0:0:0:99:5",
               "port" => 5555,
               "kind" => "tcp"
             }) == :ok

      assert %{adb: %{address: "fd7a:115c:a1e0::99:5"}} = Phone.status(device.id)
    end

    test "a report that says the same again tells nobody and is not written each time" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())
      %{adb: %{at: at}} = Phone.status(device.id)

      Phone.subscribe()
      Phoenix.PubSub.subscribe(Joseph.PubSub, Adb.topic(device.id))
      assert Adb.report(device.id, wireless()) == :ok

      device_id = device.id
      # Whoever waits for the phone's answer hears, and nobody else.
      assert_receive {:phone_adb, ^device_id}
      refute_receive {:phone_changed, _}, 20
      assert %{adb: %{at: ^at}} = Phone.status(device.id)
    end

    test "a report of no port says the phone found none" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())

      assert Adb.report(device.id, %{"type" => "adb", "port" => nil}) == :ok
      assert %{adb: %{address: nil, port: nil, at: %DateTime{}}} = Phone.status(device.id)
    end

    test "nothing that could point adb away from the phone is taken, and the last report stays" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())

      for {bad, why} <- [
            {%{"address" => "192.0.2.42", "port" => 38_605, "kind" => "tls"}, :invalid},
            {%{"address" => "127.0.0.1", "port" => 5555, "kind" => "tcp"}, :invalid},
            {%{"address" => "evil.example", "port" => 5555, "kind" => "tcp"}, :invalid},
            {%{"address" => "100.99.0.5", "port" => 22, "kind" => "tcp"}, :invalid},
            {%{"address" => "100.99.0.5", "port" => 1023, "kind" => "tcp"}, :invalid},
            {%{"address" => "100.99.0.5", "port" => 65_536, "kind" => "tcp"}, :invalid},
            {%{"address" => "100.99.0.5", "port" => "5555", "kind" => "tcp"}, :invalid},
            {%{"address" => "100.99.0.5", "port" => 5555, "kind" => "ssh"}, :invalid},
            {%{"address" => "100.99.0.5 -s other", "port" => 5555, "kind" => "tcp"}, :invalid},
            {%{"address" => "100.099.0.5", "port" => 5555, "kind" => "tcp"}, :invalid},
            {%{"address" => "::ffff:100.99.0.5", "port" => 5555, "kind" => "tcp"}, :invalid},
            {%{"address" => "100.99.0.5", "port" => 5555}, :invalid},
            {%{"port" => 5555, "kind" => "tcp"}, :invalid},
            {%{}, :invalid},
            {"100.99.0.5:5555", :invalid},
            # Inside the tailnet, and not the phone: another node, an
            # address no node has, and the tailnet's own service.
            {%{"address" => "100.99.0.3", "port" => 5555, "kind" => "tcp"}, :not_the_phone},
            {%{"address" => "100.99.0.2", "port" => 5555, "kind" => "tcp"}, :not_the_phone},
            {%{"address" => "100.99.0.77", "port" => 5555, "kind" => "tcp"}, :not_the_phone},
            {%{"address" => "100.100.100.100", "port" => 5555, "kind" => "tcp"}, :not_the_phone}
          ] do
        assert Adb.report(device.id, bad) == {:error, why}, "#{inspect(bad)}"
      end

      assert %{adb: %{address: "100.99.0.5", port: 38_605}} = Phone.status(device.id)
    end

    test "a second device cannot take the phone's address over" do
      {real, _key} = phone("The phone")
      :ok = Adb.report(real.id, wireless(38_605))

      # Another app, enrolled from another login, claims the same phone
      # with a port of its own choosing.
      {fake, _key} = phone("A later enrolment")
      assert Adb.report(fake.id, wireless(40_000)) == {:error, {:held, real.id}}
      assert Phone.status(fake.id).adb == nil

      # It is still the first one's address that is given.
      assert {:ok, %{port: 38_605, device: "The phone"}} = Adb.current()

      # Once the first is logged out, the address is free again.
      Auth.revoke_device(real.id)
      assert Adb.report(fake.id, wireless(40_000)) == :ok
    end
  end

  describe "current/1" do
    test "a phone that was not used for 30 days is no phone, and frees its address" do
      {real, _key} = phone("The phone")
      {other, _key} = phone("Another")
      :ok = Adb.report(real.id, wireless(38_605))

      almost_unused(real)
      assert {:ok, %{device: "The phone"}} = Adb.current()

      unused(real)
      assert Adb.report(other.id, wireless(40_000)) == :ok
      assert {:ok, %{port: 40_000, device: "Another"}} = Adb.current()
    end

    test "with no app enrolled there is no phone" do
      device("A browser")
      assert Adb.current() == {:error, :no_phone}
    end

    test "an app that is not connected gives its last report, marked as such" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())

      assert {:ok, info} = Adb.current()

      assert %{address: "100.99.0.5", port: 38_605, kind: "tls", fresh: false, connected: false} =
               info

      assert info.device == device.name
      assert info.node == "pixel"
      assert Adb.target(info) == "100.99.0.5:38605"
    end

    test "a connected app is asked again, and its new answer is the one given" do
      {device, key} = phone()
      :ok = Adb.report(device.id, wireless(38_605))
      aged(device)
      connection(key, [wireless(41_233)])

      assert {:ok, %{port: 41_233, fresh: true, connected: true}} = Adb.current()
    end

    test "a report made a moment ago is not asked for again, and one caller asks at a time" do
      {device, key} = phone()
      :ok = Adb.report(device.id, wireless(38_605))
      aged(device)
      test = self()

      pid =
        spawn(fn ->
          Phoenix.PubSub.subscribe(Joseph.PubSub, Phone.device_topic(key.device_id))
          Phone.connected(key)
          send(test, :connected)
          count_asks(key.device_id, test)
        end)

      on_exit(fn -> Process.exit(pid, :kill) end)
      assert_receive :connected

      callers = for _ <- 1..5, do: Task.async(fn -> Adb.current() end)
      answers = Task.await_many(callers)

      assert Enum.all?(answers, &match?({:ok, %{port: 41_233, fresh: true}}, &1))
      # Five callers, and the phone was asked once.
      assert_receive :asked
      refute_receive :asked, 50
    end

    test "a connected app that does not answer in time gives its last report" do
      {device, key} = phone()
      :ok = Adb.report(device.id, wireless())
      aged(device)
      connection(key, [:silent])

      assert {:ok, %{port: 38_605, fresh: false, connected: true}} = Adb.current(timeout: 50)
    end

    test "a phone that found no adb, or has said nothing, is an error with what is known" do
      {device, key} = phone()
      assert {:error, {:no_adb, %{at: nil, connected: false}}} = Adb.current()

      connection(key, [%{"port" => nil}])
      assert {:error, {:no_adb, %{at: %DateTime{}, fresh: true, port: nil}}} = Adb.current()
      assert device.id == key.device_id
    end

    test "which phone it is does not follow whoever reported last" do
      {first, _} = phone("First")
      {second, _} = phone("Second")
      :ok = Adb.report(first.id, wireless(2135))
      # Another Android node of the tailnet, reporting later.
      :ok = Adb.report(second.id, %{"address" => "100.99.0.6", "port" => 3246, "kind" => "tls"})

      assert {:ok, %{port: 2135, device: "First", node: "pixel"}} = Adb.current()

      # Reporting again changes nothing about that.
      :ok = Adb.report(second.id, %{"address" => "100.99.0.6", "port" => 3247, "kind" => "tls"})
      assert {:ok, %{device: "First"}} = Adb.current()

      # A phone that has been logged out is not asked about.
      Auth.revoke_device(first.id)
      assert {:ok, %{port: 3247, device: "Second", node: "tablet"}} = Adb.current()
    end

    test "an IPv6 address is written as adb takes it" do
      assert Adb.target(%{address: "fd7a:115c:a1e0::99:5", port: 5555}) ==
               "[fd7a:115c:a1e0::99:5]:5555"
    end
  end

  describe "the joseph command's request" do
    defp ask(caller \\ nil) do
      ~s({"jsonrpc":"2.0","id":1,"method":"joseph/phone_adb","params":{}})
      |> Protocol.handle_line(caller)
      |> IO.iodata_to_binary()
      |> Jason.decode!()
    end

    test "gives the address to a caller with no session, as the login request does" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())

      assert %{
               "result" =>
                 %{
                   "target" => "100.99.0.5:38605",
                   "address" => "100.99.0.5",
                   "port" => 38_605,
                   "kind" => "tls",
                   "fresh" => false,
                   "connected" => false,
                   "at" => at
                 } = result
             } = ask()

      assert {:ok, _time, 0} = DateTime.from_iso8601(at)
      # No program is named unless the server is set to one.
      refute Map.has_key?(result, "adb")
    end

    test "names the adb program the server is set to, for the command to run" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())
      before = Application.get_env(:joseph, :phone, [])
      Application.put_env(:joseph, :phone, Keyword.put(before, :adb, "/opt/platform-tools/adb"))
      on_exit(fn -> Application.put_env(:joseph, :phone, before) end)

      assert %{"result" => %{"target" => "100.99.0.5:38605", "adb" => "/opt/platform-tools/adb"}} =
               ask()
    end

    test "says when there is no phone, or the phone found no adb" do
      assert %{"result" => %{"error" => "no_phone"}} = ask()

      phone()
      assert %{"result" => %{"error" => "no_adb", "at" => nil}} = ask()
    end

    # This shows less than it may seem to. An agent's own connection
    # carries its session's token and is not answered, but the same agent
    # can run `joseph phone adb-address`, which opens the socket with no
    # token, as any process of the server's user can. The request is not a
    # secret kept from tasks: a task that needs the phone is meant to run
    # the command.
    test "a connection that carries a session's token is not answered" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())
      {:ok, session} = Joseph.Sessions.create_session(%{kind: "worker"})

      assert %{"error" => _} = ask(session)
    end
  end
end
