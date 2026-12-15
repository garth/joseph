defmodule Joseph.Phone.AdbTest do
  use Joseph.DataCase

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

  defp wireless(port \\ 38_605), do: %{"address" => "100.64.0.5", "port" => port, "kind" => "tls"}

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
      assert Adb.tailnet?("100.64.0.5")
      assert Adb.tailnet?("100.127.255.254")
      assert Adb.tailnet?("fd7a:115c:a1e0::5")
      assert Adb.tailnet?("fd7a:115c:a1e0:ab12::1")
    end

    test "takes nothing else" do
      for address <- [
            "100.63.255.255",
            "100.128.0.1",
            "192.168.0.42",
            "127.0.0.1",
            "10.0.0.1",
            "8.8.8.8",
            "::1",
            "fd7a:115c:a1e1::5",
            "fe80::1",
            "joseph.tail.llia.ms",
            "100.64.0.5:5555",
            "100.64.0.5 ",
            "100.64.5",
            "",
            nil,
            7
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
      refute Adb.tailnet?("100.64.0.5")
    end
  end

  describe "report/2" do
    test "keeps the address, the port and the kind, with the time" do
      {device, _key} = phone()
      Phone.subscribe()

      assert Adb.report(device.id, wireless()) == :ok

      assert %{adb: %{address: "100.64.0.5", port: 38_605, kind: "tls", at: %DateTime{}}} =
               Phone.status(device.id)

      device_id = device.id
      assert_receive {:phone_changed, ^device_id}

      assert Adb.report(device.id, %{"address" => "100.64.0.5", "port" => 5555, "kind" => "tcp"}) ==
               :ok

      assert %{adb: %{port: 5555, kind: "tcp"}} = Phone.status(device.id)
    end

    test "a report of no port says the phone found none" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())

      assert Adb.report(device.id, %{"type" => "adb", "port" => nil}) == :ok
      assert %{adb: %{address: nil, port: nil, at: %DateTime{}}} = Phone.status(device.id)
    end

    test "nothing that could point adb outside the tailnet is taken, and the last report stays" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())

      for bad <- [
            %{"address" => "192.168.0.42", "port" => 38_605, "kind" => "tls"},
            %{"address" => "127.0.0.1", "port" => 5555, "kind" => "tcp"},
            %{"address" => "evil.example", "port" => 5555, "kind" => "tcp"},
            %{"address" => "100.64.0.5", "port" => 22, "kind" => "tcp"},
            %{"address" => "100.64.0.5", "port" => 1023, "kind" => "tcp"},
            %{"address" => "100.64.0.5", "port" => 65_536, "kind" => "tcp"},
            %{"address" => "100.64.0.5", "port" => "5555", "kind" => "tcp"},
            %{"address" => "100.64.0.5", "port" => 5555, "kind" => "ssh"},
            %{"address" => "100.64.0.5 -s other", "port" => 5555, "kind" => "tcp"},
            %{"address" => "100.64.0.5", "port" => 5555},
            %{"port" => 5555, "kind" => "tcp"},
            %{},
            "100.64.0.5:5555"
          ] do
        assert Adb.report(device.id, bad) == {:error, :invalid}
      end

      assert %{adb: %{address: "100.64.0.5", port: 38_605}} = Phone.status(device.id)
    end
  end

  describe "current/1" do
    test "with no app enrolled there is no phone" do
      device("A browser")
      assert Adb.current() == {:error, :no_phone}
    end

    test "an app that is not connected gives its last report, marked as such" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())

      assert {:ok, info} = Adb.current()

      assert %{address: "100.64.0.5", port: 38_605, kind: "tls", fresh: false, connected: false} =
               info

      assert info.device == device.name
      assert Adb.target(info) == "100.64.0.5:38605"
    end

    test "a connected app is asked again, and its new answer is the one given" do
      {device, key} = phone()
      :ok = Adb.report(device.id, wireless(38_605))
      connection(key, [wireless(41_233)])

      assert {:ok, %{port: 41_233, fresh: true, connected: true}} = Adb.current()
    end

    test "a connected app that does not answer in time gives its last report" do
      {device, key} = phone()
      :ok = Adb.report(device.id, wireless())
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

    test "of several phones, the one that reported last is the one" do
      {first, _} = phone("First")
      {second, _} = phone("Second")
      :ok = Adb.report(first.id, wireless(1111 + 1024))
      :ok = Adb.report(second.id, wireless(2222 + 1024))

      assert {:ok, %{port: 3246, device: "Second"}} = Adb.current()

      # A phone that has been logged out is not asked about.
      Auth.revoke_device(second.id)
      assert {:ok, %{port: 2135, device: "First"}} = Adb.current()
    end

    test "an IPv6 address is written as adb takes it" do
      assert Adb.target(%{address: "fd7a:115c:a1e0::5", port: 5555}) == "[fd7a:115c:a1e0::5]:5555"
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
               "result" => %{
                 "target" => "100.64.0.5:38605",
                 "address" => "100.64.0.5",
                 "port" => 38_605,
                 "kind" => "tls",
                 "fresh" => false,
                 "connected" => false,
                 "at" => at
               }
             } = ask()

      assert {:ok, _time, 0} = DateTime.from_iso8601(at)
    end

    test "says when there is no phone, or the phone found no adb" do
      assert %{"result" => %{"error" => "no_phone"}} = ask()

      phone()
      assert %{"result" => %{"error" => "no_adb", "at" => nil}} = ask()
    end

    test "an agent's session is not answered" do
      {device, _key} = phone()
      :ok = Adb.report(device.id, wireless())
      {:ok, session} = Joseph.Sessions.create_session(%{kind: "worker"})

      assert %{"error" => _} = ask(session)
    end
  end
end
