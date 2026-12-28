defmodule Joseph.PushTest do
  use Joseph.DataCase

  alias Joseph.Auth
  alias Joseph.Push
  alias Joseph.Push.{Message, Notifier, Subscription}

  @curve :prime256v1

  # What a browser holds: its key pair and its secret.
  defp browser do
    {public, private} = :crypto.generate_key(:ecdh, @curve)
    %{public: public, private: private, auth: :crypto.strong_rand_bytes(16)}
  end

  defp subscription(browser, endpoint \\ "https://push.example/send/abc") do
    %{
      "endpoint" => endpoint,
      "keys" => %{"p256dh" => Message.b64(browser.public), "auth" => Message.b64(browser.auth)}
    }
  end

  defp device(name \\ "Phone") do
    link = Auth.create_login_link()

    {:ok, device, _token} =
      link.url |> String.split("/") |> List.last() |> Auth.redeem_login_link(name)

    device
  end

  # A device with a subscription, whose endpoint ends in its name.
  defp subscribed(name) do
    device = device(name)
    :ok = Push.subscribe(device, subscription(browser(), "https://push.example/#{name}"))
    device
  end

  defp subscription_id(device),
    do: Repo.one!(from s in Subscription, where: s.device_id == ^device.id, select: s.id)

  defp at(%DateTime{} = at, seconds), do: DateTime.add(at, seconds, :second)

  # An `alert:` for the notifier that says what it was given, and that
  # everyone in it was told.
  defp tells(test) do
    fn notification, to ->
      send(test, {:alerted, notification, to})
      %{apps: [], browsers: [], told: true}
    end
  end

  # Answers each push with `status`, a number or a function of the path,
  # and tells the test its path.
  defp push_service(test, status \\ 201) do
    Req.Test.set_req_test_to_shared()

    Req.Test.stub(Push, fn conn ->
      send(test, {:pushed, conn.request_path})
      status = if is_function(status), do: status.(conn.request_path), else: status
      Plug.Conn.send_resp(conn, status, "")
    end)
  end

  # The name a request was addressed to, which is not the address it was
  # sent to.
  defp host(conn), do: conn |> Plug.Conn.get_req_header("host") |> List.first()

  defp tasks, do: start_supervised!({Task.Supervisor, name: Joseph.Push.TaskSupervisor})

  # Waits until the tasks that send have ended.
  defp done do
    eventually(fn ->
      Process.sleep(50)
      Task.Supervisor.children(Joseph.Push.TaskSupervisor) == []
    end)
  end

  defp worker do
    {:ok, session} = Joseph.Sessions.create_session(%{kind: "worker", name: "builder"})
    session
  end

  defp event(session, type, payload) do
    {:ok, event} = Joseph.Sessions.append_event(session.id, %{type: type, payload: payload})
    event
  end

  defp count(message, n \\ 0) do
    receive do
      ^message -> count(message, n + 1)
    after
      0 -> n
    end
  end

  # Whether a notifier has done all it is going to about the logins.
  defp idle?(notifier) do
    state = :sys.get_state(notifier)
    state.logins == [] and state.sending == %{} and MapSet.size(state.telling) == 0
  end

  defp alerted?(device), do: Repo.get!(Auth.Device, device.id).alerted_at != nil

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end

  defp logged_in_at(device, at) do
    Repo.update_all(from(d in Auth.Device, where: d.id == ^device.id), set: [inserted_at: at])
    %{device | inserted_at: at}
  end

  # Reads a message the way a browser does (RFC 8291).
  defp decrypt(body, browser) do
    <<salt::binary-size(16), 4096::32, 65, server_public::binary-size(65), rest::binary>> = body
    size = byte_size(rest) - 16
    <<encrypted::binary-size(^size), tag::binary-size(16)>> = rest

    shared = :crypto.compute_key(:ecdh, server_public, browser.private, @curve)

    hkdf = fn salt, input, info, length ->
      key = :crypto.mac(:hmac, :sha256, salt, input)
      :hmac |> :crypto.mac(:sha256, key, info <> <<1>>) |> binary_part(0, length)
    end

    input =
      hkdf.(browser.auth, shared, "WebPush: info" <> <<0>> <> browser.public <> server_public, 32)

    key = hkdf.(salt, input, "Content-Encoding: aes128gcm" <> <<0>>, 16)
    nonce = hkdf.(salt, input, "Content-Encoding: nonce" <> <<0>>, 12)

    case :crypto.crypto_one_time_aead(:aes_128_gcm, key, nonce, encrypted, "", tag, false) do
      :error -> :error
      plain -> String.trim_trailing(plain, <<2>>)
    end
  end

  describe "Message" do
    test "only the browser it is for can read a message" do
      browser = browser()
      body = Message.encrypt("hello there", browser.public, browser.auth)

      assert decrypt(body, browser) == "hello there"
      refute body =~ "hello there"
      assert :error == decrypt(body, %{browser | auth: :crypto.strong_rand_bytes(16)})
    end

    test "the authorization header is a token signed with the server's key" do
      {public, private} = Message.generate_key()

      "vapid t=" <> rest =
        Message.authorization(
          "https://push.example/send/abc",
          "mailto:me@example.com",
          public,
          private,
          1_000
        )

      [token, key] = String.split(rest, ", k=")
      assert key == Message.b64(public)

      [header, claims, signature] = String.split(token, ".")

      assert %{"alg" => "ES256", "typ" => "JWT"} =
               header |> Base.url_decode64!(padding: false) |> Jason.decode!()

      assert %{"aud" => "https://push.example", "sub" => "mailto:me@example.com", "exp" => 44_200} =
               claims |> Base.url_decode64!(padding: false) |> Jason.decode!()

      <<r::256, s::256>> = Base.url_decode64!(signature, padding: false)
      der = :public_key.der_encode(:"ECDSA-Sig-Value", {:"ECDSA-Sig-Value", r, s})
      assert :crypto.verify(:ecdsa, :sha256, header <> "." <> claims, der, [public, @curve])
    end
  end

  describe "subscriptions" do
    test "a device subscribes and unsubscribes" do
      device = device()
      refute Push.subscribed?(device)

      assert :ok = Push.subscribe(device, subscription(browser()))
      assert Push.subscribed?(device)

      assert :ok = Push.unsubscribe(device)
      refute Push.subscribed?(device)
    end

    test "only a well-formed HTTPS subscription is taken" do
      device = device()
      browser = browser()

      assert {:error, :invalid_subscription} =
               Push.subscribe(device, subscription(browser, "http://push.example/x"))

      assert {:error, :invalid_subscription} =
               Push.subscribe(device, subscription(browser, "file:///etc/passwd"))

      assert {:error, :invalid_subscription} =
               Push.subscribe(device, %{"endpoint" => "https://push.example/x"})

      bad_key = put_in(subscription(browser), ["keys", "p256dh"], "short")
      assert {:error, :invalid_subscription} = Push.subscribe(device, bad_key)
    end

    test "an address that no public push service can have is not taken" do
      device = device()

      for address <- [
            "https://127.0.0.1/x",
            "https://192.168.1.10/x",
            "https://[::1]/x",
            "https://2130706433/x",
            "https://0x7f.1/x",
            "https://127.1/x",
            "https://localhost/x",
            "https://router/x",
            "https://db.localhost/x",
            "https://nas.local/x",
            "https://NAS.Local/x",
            "https://nas.local./x",
            "https://metadata.google.internal/x",
            "https://joseph.tail1234.ts.net/x",
            "https://push.example:8443/x",
            "https://user@push.example/x",
            "https://push.example\\@127.0.0.1/x"
          ] do
        assert {address, {:error, :invalid_subscription}} ==
                 {address, Push.subscribe(device, subscription(browser(), address))}
      end

      for address <- [
            "https://fcm.googleapis.com/fcm/send/a:b",
            "https://updates.push.services.mozilla.com/wpush/v2/a",
            "https://web.push.apple.com/a",
            "https://wns2-par02p.notify.windows.com/w/?token=a"
          ] do
        assert {address, :ok} ==
                 {address, Push.subscribe(device, subscription(browser(), address))}
      end
    end

    # The server's own answer when two devices claim one new subscription
    # at the same moment, over two real connections.
    test "two devices claiming one new subscription at once leave one row" do
      alias Ecto.Adapters.SQL.Sandbox
      endpoint = "https://push.example/claimed-at-once"
      browser = browser()

      devices =
        Sandbox.unboxed_run(Repo, fn ->
          for name <- ~w(One Two) do
            Repo.insert!(%Auth.Device{
              name: name,
              method: "link",
              token_hash: :crypto.strong_rand_bytes(32),
              last_seen_at: DateTime.utc_now()
            })
          end
        end)

      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.delete_all(from s in Subscription, where: s.endpoint == ^endpoint)
          for device <- devices, do: Repo.delete!(device)
        end)
      end)

      for _ <- 1..20 do
        results =
          devices
          |> Enum.map(fn device ->
            Task.async(fn ->
              Sandbox.unboxed_run(Repo, fn ->
                Push.subscribe(device, subscription(browser, endpoint))
              end)
            end)
          end)
          |> Task.await_many(20_000)

        assert results == [:ok, :ok]

        Sandbox.unboxed_run(Repo, fn ->
          assert {1, _} = Repo.delete_all(from s in Subscription, where: s.endpoint == ^endpoint)
        end)
      end
    end

    test "a key that is the right length but no point on the curve is not taken" do
      not_a_point = Message.b64(<<4>> <> :binary.copy(<<0>>, 64))
      bad = put_in(subscription(browser()), ["keys", "p256dh"], not_a_point)

      assert {:error, :invalid_subscription} = Push.subscribe(device(), bad)
      assert Repo.all(Subscription) == []
    end

    # The address alone is no proof of holding a subscription: another
    # device that learnt it could otherwise take the notifications, or
    # spoil them with keys of its own.
    test "another device's subscription moves only with its own keys" do
      owner = device("Owner")
      other = device("Other")
      browser = browser()
      :ok = Push.subscribe(owner, subscription(browser))

      assert {:error, :invalid_subscription} = Push.subscribe(other, subscription(browser()))
      assert [%Subscription{device_id: device_id} = held] = Repo.all(Subscription)
      assert device_id == owner.id
      assert held.p256dh == Message.b64(browser.public)

      # The browser itself, logged in again as another device, has them.
      assert :ok = Push.subscribe(other, subscription(browser))
      assert [%Subscription{device_id: device_id}] = Repo.all(Subscription)
      assert device_id == other.id
    end

    test "a device may give its own subscription new keys" do
      device = device()
      :ok = Push.subscribe(device, subscription(browser()))
      renewed = browser()

      assert :ok = Push.subscribe(device, subscription(renewed))
      assert [%Subscription{p256dh: p256dh}] = Repo.all(Subscription)
      assert p256dh == Message.b64(renewed.public)
    end

    test "the server's key is made once" do
      key = Push.public_key()
      assert byte_size(Base.url_decode64!(key, padding: false)) == 65
      assert Push.public_key() == key
    end
  end

  describe "notify/2" do
    test "nothing is posted to a name that points inside, however often it is tried" do
      test = self()

      Req.Test.stub(Joseph.Push, fn conn ->
        send(test, {:posted, host(conn)})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      :ok = Push.subscribe(device(), subscription(browser(), "https://inside.example/x"))
      :ok = Push.subscribe(device(), subscription(browser(), "https://push.example/x"))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Push.notify(%{title: "Hello"}, retries: [1]) == 1
        end)

      assert log |> String.split("is not on the public internet") |> length() == 3
      assert_received {:posted, "push.example"}
      refute_received {:posted, _}
    end

    # A DNS blocker or a captive portal can answer so for a moment.
    test "a push service whose name leads to a private address for a moment is tried again" do
      resolver = Application.fetch_env!(:joseph, :push_resolver)
      on_exit(fn -> Application.put_env(:joseph, :push_resolver, resolver) end)
      {:ok, lookups} = Agent.start_link(fn -> 0 end)

      Application.put_env(:joseph, :push_resolver, fn _host ->
        if Agent.get_and_update(lookups, &{&1, &1 + 1}) == 0,
          do: {:ok, [{0, 0, 0, 0}]},
          else: {:ok, [{93, 184, 216, 34}]}
      end)

      laptop = subscribed("laptop")
      push_service(self())
      to = %{apps: [], browsers: [laptop.id]}

      ExUnit.CaptureLog.capture_log(fn ->
        assert %{browsers: [], subscriptions: [left]} = Push.tell(%{title: "Hello"}, to)
        assert left == subscription_id(laptop)
        refute_received {:pushed, _}

        assert %{subscriptions: []} =
                 Push.tell(%{title: "Hello"}, %{apps: [], subscriptions: [left]})

        assert_received {:pushed, "/laptop"}
      end)
    end

    # A name can be pointed somewhere else between the check and the
    # connection.
    test "connects to the address the check approved, with the name for TLS" do
      resolver = Application.fetch_env!(:joseph, :push_resolver)
      options = Application.fetch_env!(:joseph, :push_req_options)

      on_exit(fn ->
        Application.put_env(:joseph, :push_resolver, resolver)
        Application.put_env(:joseph, :push_req_options, options)
      end)

      {:ok, lookups} = Agent.start_link(fn -> 0 end)

      Application.put_env(:joseph, :push_resolver, fn _host ->
        if Agent.get_and_update(lookups, &{&1, &1 + 1}) == 0,
          do: {:ok, [{93, 184, 216, 34}, {93, 184, 216, 35}]},
          else: {:ok, [{192, 168, 1, 10}]}
      end)

      Application.put_env(:joseph, :push_req_options, adapter: Joseph.PushAdapter)

      laptop = subscribed("laptop")
      six = device("six")
      :ok = Push.subscribe(six, subscription(browser(), "https://push.example/six"))

      assert %{told: true} = Push.tell(%{title: "Hello"}, %{apps: [], browsers: [laptop.id]})
      assert_received {:requested, request}
      assert URI.to_string(request.url) == "https://93.184.216.34/laptop"
      assert Req.Request.get_header(request, "host") == ["push.example"]
      assert request.options.finch[:conn_opts][:hostname] == "push.example"
      assert Agent.get(lookups, & &1) == 1

      # An IPv6 address goes in brackets, and the connection is told so.
      Application.put_env(:joseph, :push_resolver, fn _ ->
        {:ok, [{0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111}]}
      end)

      assert %{told: true} = Push.tell(%{title: "Hello"}, %{apps: [], browsers: [six.id]})
      assert_received {:requested, request}
      assert URI.to_string(request.url) == "https://[2606:4700::1111]/six"
      assert Req.Request.get_header(request, "host") == ["push.example"]
      assert request.options.finch[:conn_opts][:transport_opts] == [inet6: true]
    end

    test "an address that is not well formed is refused for good" do
      Repo.insert!(%Subscription{
        device_id: device("Old").id,
        endpoint: "https://192.168.1.10/x",
        p256dh: Message.b64(browser().public),
        auth: Message.b64(:crypto.strong_rand_bytes(16))
      })

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Push.notify(%{title: "Hello"}, retries: [60_000]) == 0
        end)

      assert log =~ "is not on the public internet"
    end

    # A push service can take the request and never finish its answer.
    test "a push service that never finishes is stopped, tried again, and holds up nobody" do
      Application.put_env(:joseph, :push_send_within, 300)
      on_exit(fn -> Application.delete_env(:joseph, :push_send_within) end)

      devices = for name <- ~w(hangs laptop phone tablet), do: subscribed(name)
      ids = for d <- devices, do: d.id

      push_service(self(), fn path ->
        if path == "/hangs", do: Process.sleep(:infinity), else: 201
      end)

      telling = Task.async(fn -> Push.tell(%{title: "Hello"}, %{apps: [], browsers: ids}) end)
      for path <- ~w(/laptop /phone /tablet), do: assert_receive({:pushed, ^path}, 200)

      assert {:ok, %{subscriptions: [left]}} =
               Task.yield(telling, 5_000) || Task.shutdown(telling)

      assert left == subscription_id(hd(devices))
    end

    test "no more than eight pushes are sent at once, by however many senders" do
      {:ok, sending} = Agent.start_link(fn -> {0, 0} end)
      ids = for n <- 1..12, do: subscribed("device#{n}").id
      Req.Test.set_req_test_to_shared()

      Req.Test.stub(Push, fn conn ->
        Agent.update(sending, fn {now, most} -> {now + 1, max(now + 1, most)} end)
        Process.sleep(100)
        Agent.update(sending, fn {now, most} -> {now - 1, most} end)
        Plug.Conn.send_resp(conn, 201, "")
      end)

      telling =
        for half <- Enum.chunk_every(ids, 6) do
          Task.async(fn -> Push.tell(%{title: "Hello"}, %{apps: [], browsers: half}) end)
        end

      assert [%{told: true}, %{told: true}] = Task.await_many(telling, 5_000)
      assert Agent.get(sending, & &1) == {0, 8}
      assert Joseph.Push.Slots.held() == 0
    end

    # The time limit is for the send, and a send that waited for its turn
    # still has all of it.
    test "a send's time begins when its turn comes" do
      Application.put_env(:joseph, :push_send_within, 300)
      on_exit(fn -> Application.delete_env(:joseph, :push_send_within) end)
      ids = for n <- 1..9, do: subscribed("device#{n}").id

      push_service(self(), fn path ->
        if path != "/device9", do: Process.sleep(200)
        201
      end)

      assert %{apps: [], browsers: [], told: true} =
               Push.tell(%{title: "Hello"}, %{apps: [], browsers: ids})
    end

    test "a push service's reason is logged, and no more of its answer" do
      :ok = Push.subscribe(device(), subscription(browser(), "https://push.example/x"))

      refused = fn body ->
        Req.Test.stub(Push, &Plug.Conn.send_resp(&1, 400, body))
        ExUnit.CaptureLog.capture_log(fn -> assert Push.notify(%{title: "Hello"}) == 0 end)
      end

      assert refused.(~s({"reason":"BadJwtToken"})) =~ "Push refused with status 400: BadJwtToken"

      # Only the start of a long answer is kept, so it cannot be read.
      long = Jason.encode!(%{reason: "BadJwtToken", more: String.duplicate("x", 100_000)})

      for body <- ["Authorization: vapid t=abc", ~s({"reason":"vapid t=abc"}), long] do
        log = refused.(body)
        assert log =~ "Push refused with status 400"
        refute log =~ "vapid"
        refute log =~ "BadJwtToken"
        refute log =~ "xxx"
      end
    end

    test "a name that cannot be looked up is tried again" do
      :ok = Push.subscribe(device(), subscription(browser(), "https://unknown.example/x"))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Push.notify(%{title: "Hello"}, retries: [1]) == 0
        end)

      assert log |> String.split("could not be looked up: :nxdomain") |> length() == 3
    end

    test "a redirect is not followed" do
      test = self()

      Req.Test.stub(Joseph.Push, fn conn ->
        send(test, {:asked, host(conn)})

        conn
        |> Plug.Conn.put_resp_header("location", "https://127.0.0.1/inside")
        |> Plug.Conn.send_resp(302, "")
      end)

      :ok = Push.subscribe(device(), subscription(browser()))
      ExUnit.CaptureLog.capture_log(fn -> assert Push.notify(%{title: "Hello"}) == 0 end)
      assert_received {:asked, "push.example"}
      refute_received {:asked, _}
    end

    test "sends each subscribed device a message it can read" do
      browser = browser()
      :ok = Push.subscribe(device(), subscription(browser))
      test = self()

      Req.Test.stub(Push, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:pushed, conn, body})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      assert Push.notify(%{title: "Joseph", body: "Done.", url: "/", ignored: "x"}) == 1

      assert_received {:pushed, conn, body}
      assert conn.method == "POST"
      assert conn.host == "93.184.216.34"
      assert host(conn) == "push.example"
      assert conn.request_path == "/send/abc"
      # The content-encoding header is sent too; Req's test adapter takes it off.
      assert ["vapid t=" <> _] = Plug.Conn.get_req_header(conn, "authorization")
      assert ["86400"] = Plug.Conn.get_req_header(conn, "ttl")

      assert %{"title" => "Joseph", "body" => "Done.", "url" => "/"} =
               body |> decrypt(browser) |> Jason.decode!()

      refute body |> decrypt(browser) =~ "ignored"
    end

    test "can go to one device, and skips devices that are logged out" do
      first = device("First")
      second = device("Second")
      :ok = Push.subscribe(first, subscription(browser(), "https://push.example/first"))
      :ok = Push.subscribe(second, subscription(browser(), "https://push.example/second"))
      test = self()

      Req.Test.stub(Push, fn conn ->
        send(test, {:pushed, conn.request_path})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      assert Push.notify(%{title: "x"}, device: first) == 1
      assert_received {:pushed, "/first"}
      refute_received {:pushed, "/second"}

      Auth.revoke_device(first.id)
      assert Push.notify(%{title: "x"}) == 1
      assert_received {:pushed, "/second"}
      refute_received {:pushed, "/first"}
    end

    test "sends nothing to a device that was not used for 30 days" do
      almost = subscribed("almost")
      gone = subscribed("gone")
      Joseph.DeviceHelpers.almost_unused(almost)
      Joseph.DeviceHelpers.unused(gone)
      push_service(self(), fn _path -> 201 end)

      assert Push.notify(%{title: "x"}) == 1
    end

    test "tells devices by their ids, one logged out since among them, and says who is left" do
      [gone, fine, busy, refuses, other] =
        for name <- ~w(gone fine busy refuses other), do: subscribed(name)

      :ok = Auth.revoke_device(gone.id)

      push_service(self(), fn
        "/busy" -> 503
        "/refuses" -> 400
        _ -> 201
      end)

      silent = device("Without a subscription")
      ids = for d <- [gone, fine, busy, refuses, silent], do: d.id

      assert Push.tell(%{title: "x"}, %{apps: ids, browsers: ids}) == %{
               apps: [],
               browsers: [],
               subscriptions: [subscription_id(busy)],
               told: true
             }

      for path <- ~w(/gone /fine /busy /refuses), do: assert_received({:pushed, ^path})
      refute_received {:pushed, _}

      # An ordinary notification goes only to those still logged in.
      assert Push.notify(%{title: "x"}) == 2
      refute_received {:pushed, "/gone"}

      assert Push.reachable() == MapSet.new([gone.id, fine.id, busy.id, refuses.id, other.id])
    end

    test "tries a push service that failed again, when asked to" do
      :ok = Push.subscribe(device(), subscription(browser(), "https://push.example/flaky"))
      :ok = Push.subscribe(device(), subscription(browser(), "https://push.example/refuses"))
      {:ok, tries} = Agent.start_link(fn -> 0 end)
      test = self()

      Req.Test.stub(Push, fn conn ->
        send(test, {:pushed, conn.request_path})

        case conn.request_path do
          "/refuses" ->
            Plug.Conn.send_resp(conn, 400, "no")

          "/flaky" ->
            if Agent.get_and_update(tries, &{&1, &1 + 1}) < 2,
              do: Plug.Conn.send_resp(conn, 503, "busy"),
              else: Plug.Conn.send_resp(conn, 201, "")
        end
      end)

      assert Push.notify(%{title: "x"}, retries: [0, 0, 0]) == 1
      # A refusal is final; a busy service is tried until it takes it.
      assert_received {:pushed, "/refuses"}
      refute_received {:pushed, "/refuses"}
      for _ <- 1..3, do: assert_received({:pushed, "/flaky"})
      refute_received {:pushed, "/flaky"}

      # Without retries, once.
      Agent.update(tries, fn _ -> 0 end)
      assert Push.notify(%{title: "x"}) == 0
    end

    test "a subscription that cannot be encrypted for costs the others nothing" do
      good = device("Good")
      :ok = Push.subscribe(good, subscription(browser(), "https://push.example/good"))

      # As a row from before keys were checked could be.
      Repo.insert!(%Subscription{
        device_id: device("Bad").id,
        endpoint: "https://push.example/bad",
        p256dh: Message.b64(<<4>> <> :binary.copy(<<0>>, 64)),
        auth: Message.b64(:crypto.strong_rand_bytes(16))
      })

      test = self()

      Req.Test.stub(Push, fn conn ->
        send(test, {:pushed, conn.request_path})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      assert Push.notify(%{title: "x"}) == 1
      assert_received {:pushed, "/good"}
      refute_received {:pushed, "/bad"}
    end

    test "forgets a subscription the browser has dropped" do
      :ok = Push.subscribe(device(), subscription(browser()))
      Req.Test.stub(Push, &Plug.Conn.send_resp(&1, 410, "gone"))

      assert Push.notify(%{title: "x"}) == 0
      assert Repo.all(Subscription) == []
    end
  end

  describe "Notifier" do
    # With the waits the server uses, the first of which is two seconds.
    test "a push service that is down for a moment still gets the notification, once" do
      for name <- ~w(laptop tablet), do: subscribed(name)
      {:ok, down} = Agent.start_link(fn -> true end)
      tasks()

      push_service(self(), fn path ->
        if path == "/laptop" and Agent.get_and_update(down, &{&1, false}), do: 503, else: 201
      end)

      start_supervised!({Notifier, name: :retrying_notifier})
      event(worker(), "user_notified", %{"message" => "The build is done."})

      assert_receive {:pushed, "/tablet"}, 1_000
      assert_receive {:pushed, "/laptop"}, 1_000
      assert_receive {:pushed, "/laptop"}, 5_000
      assert done()
      refute_received {:pushed, _}
    end

    test "a request decided before the next try is not sent again" do
      subscribed("laptop")
      tasks()
      push_service(self(), 503)
      start_supervised!({Notifier, name: :decided_notifier, retries: [500, 0]})

      session = worker()
      asked = event(session, "permission_requested", %{"tool_name" => "Bash", "input" => %{}})
      assert_receive {:pushed, "/laptop"}, 1_000
      event(session, "permission_answered", %{"request" => asked.seq, "decision" => "allow"})
      assert done()
      refute_received {:pushed, _}

      # One that is still open is tried until the waits run out.
      event(session, "permission_requested", %{"tool_name" => "Bash", "input" => %{}})
      assert done()
      assert count({:pushed, "/laptop"}) == 3
    end

    test "a device that shows the conversation by the next try is left out of it" do
      laptop = subscribed("laptop")
      subscribed("tablet")
      tasks()
      push_service(self(), 503)
      start_supervised!({Notifier, name: :looked_notifier, retries: [500]})

      event(worker(), "user_notified", %{"message" => "The build is done."})
      assert_receive {:pushed, "/laptop"}, 1_000
      assert_receive {:pushed, "/tablet"}, 1_000

      # On screen, and not in use, or nobody would be sent it.
      {:ok, _} = JosephWeb.Presence.track_page(laptop.id, "dashboard")
      assert done()
      assert_received {:pushed, "/tablet"}
      refute_received {:pushed, _}
    end

    test "a message read on a page that was closed before the next try is not sent again" do
      laptop = subscribed("laptop")
      subscribed("tablet")
      tasks()
      push_service(self(), 503)
      start_supervised!({Notifier, name: :read_notifier, retries: [1_000]})

      event(worker(), "user_notified", %{"message" => "The build is done."})
      for _ <- 1..2, do: assert_receive({:pushed, _}, 1_000)

      page =
        Task.async(fn ->
          {:ok, _} = JosephWeb.Presence.track_page(laptop.id, "dashboard")
          JosephWeb.Presence.report_activity(laptop.id, true, 0)
          Process.sleep(200)
        end)

      Task.await(page)
      assert eventually(fn -> JosephWeb.Presence.activity() == :away end)
      assert Task.Supervisor.children(Joseph.Push.TaskSupervisor) != []
      assert done()
      refute_received {:pushed, _}

      # A message that came after it was read is another matter.
      event(worker(), "user_notified", %{"message" => "The tests are done."})
      assert done()
      assert count({:pushed, "/laptop"}) == 2
    end

    test "a catch-up is not tried again once a newer one has gone out" do
      laptop = subscribed("laptop")
      tasks()
      test = self()
      {:ok, tries} = Agent.start_link(fn -> 0 end)

      # Only the first catch-up finds the push service down.
      push_service(self(), fn _path ->
        if Agent.get_and_update(tries, &{&1, &1 + 1}) == 0, do: 503, else: 201
      end)

      start_supervised!({Notifier, name: :newest_notifier, retries: [1_000]})

      # Two requests that come while a page is in use, which then closes.
      held = fn ->
        page =
          spawn_link(fn ->
            {:ok, _} = JosephWeb.Presence.track_page(laptop.id, "other")
            JosephWeb.Presence.report_activity(laptop.id, true, 0)
            send(test, :shown)
            receive do: (:close -> :ok)
          end)

        assert_receive :shown
        session = worker()

        for _ <- 1..2,
            do: event(session, "permission_requested", %{"tool_name" => "Bash", "input" => %{}})

        :sys.get_state(:newest_notifier)
        send(page, :close)
        assert_receive {:pushed, "/laptop"}, 1_000
      end

      held.()
      held.()
      assert done()
      refute_received {:pushed, _}
    end

    test "what Joseph says to the user is a notification" do
      event = %Joseph.Sessions.Event{
        session_id: "s",
        seq: 4,
        type: "user_notified",
        payload: %{"message" => "The task has finished."}
      }

      assert %{title: "Joseph", body: "The task has finished.", url: "/"} =
               Notifier.notification(event)
    end

    test "a message sent straight to Later is no notification" do
      event = %Joseph.Sessions.Event{
        session_id: "s",
        seq: 4,
        type: "user_notified",
        payload: %{
          "message" => "I will remind you on Monday.",
          "later" => %{"until" => "2027-01-04T09:00:00Z"}
        }
      }

      assert Notifier.notification(event) == nil
    end

    test "a message is masked, then cut, and one that cannot be checked is not sent" do
      key = "sk-ant-api03-" <> String.duplicate("aB3x", 23) <> "aAA"
      # The key runs across the 300th character, where the body is cut:
      # cut first, what was left would no longer look like a key.
      message = String.duplicate("a", 280) <> " " <> key <> " and the rest"

      notification = %Joseph.Sessions.Event{
        session_id: "s",
        seq: 5,
        type: "user_notified",
        payload: %{"message" => message}
      }

      assert %{body: body} = Notifier.notification(notification)
      refute body =~ "sk-ant"
      assert String.length(body) <= 300

      # A [redacted] across the 300th character goes whole, not as `[re`.
      crossing = String.duplicate("a", 285) <> " password: hunter2hunter2 and more words"

      assert %{body: body} =
               Notifier.notification(%{notification | payload: %{"message" => crossing}})

      refute body =~ "hunter2"
      assert String.ends_with?(body, "password: …")

      too_long = String.duplicate("password: x ", 100_000)

      assert %{body: "New message from Joseph"} =
               Notifier.notification(%{notification | payload: %{"message" => too_long}})

      assert %{body: "New message from Joseph"} =
               Notifier.notification(%{notification | payload: %{"message" => %{"a" => 1}}})
    end

    test "a secret in what Joseph tells the user never goes out in a notification" do
      test = self()

      start_supervised!(
        {Notifier,
         name: :masking_notifier,
         deliver: fn notification, _seen_in -> send(test, {:delivered, notification}) end,
         withdraw: fn _target -> :ok end}
      )

      {:ok, joseph} = Joseph.Coordinator.ensure_started()
      on_exit(fn -> File.rm_rf!(Joseph.Paths.get(:config)) end)

      {:ok, _event} =
        Joseph.Tasks.notify_user(
          Joseph.Sessions.get_session(joseph.id),
          "Done. The new password: hunter2-Xq9 is set, and GH_TOKEN=ghp_R7xK2mQ9vL4pZ8wN3jH6tY1cF5bD0sA2gE7u.",
          [],
          nil
        )

      assert_receive {:delivered, %{title: "Joseph", body: body}}, 5_000
      assert body =~ "Done. The new password: [redacted]"
      refute body =~ "hunter2"
      refute body =~ "ghp_"
    end

    test "a new device is a notification for the others, saying what logged in, how and when" do
      laptop = subscribed("laptop")
      test = self()
      tasks()

      start_supervised!(
        {Notifier,
         name: :new_device_notifier,
         alert_grace: 0,
         alert_interval: 0,
         deliver: fn notification, _seen_in -> send(test, {:delivered, notification}) end,
         alert: tells(test)}
      )

      link = Auth.create_login_link()
      {:ok, new, device_token} = Auth.log_in_with_code(link.code, "Chrome on Linux")

      assert_receive {:alerted, notification, to}
      assert to == %{apps: [laptop.id], browsers: [laptop.id]}

      # How and when are the server's own; the name is what the browser
      # said of itself, and is given as that.
      assert notification.title == "New login with a login code"
      assert notification.url == "/?settings=1"
      assert notification.tag == "login-#{new.id}"

      at = Calendar.strftime(new.inserted_at, "%H:%M UTC on %-d %B")

      assert notification.body ==
               "At #{at}, from a browser reported as Chrome on Linux " <>
                 "(ID #{String.slice(new.id, 0, 8)}). " <>
                 "If this was not you, log it out in Settings."

      # Nothing that would let whoever reads the notification log in.
      text = inspect(notification)
      refute text =~ device_token
      refute text =~ link.code
      refute text =~ link.url |> String.split("/") |> List.last()
      refute text =~ new.token_hash

      refute_receive {:delivered, _}, 50
    end

    test "a login that is not in the database yet can still be put in words" do
      at = ~U[2026-12-15 13:32:10.000000Z]
      new = %Auth.Device{name: "Phone", method: "password", inserted_at: at}

      assert %{title: "New login with the password", body: body} = Notifier.notification(new)
      assert body =~ "At 13:32 UTC on 15 December, from a browser reported as Phone (no ID)."
    end

    test "the time of a new device's login is on the user's clock when a browser has said where" do
      laptop = device("Laptop")
      {:ok, _} = Auth.report_time_zone(laptop, "Europe/Vienna")

      new = %{device("Phone") | inserted_at: ~U[2026-12-15 13:32:10.000000Z], method: "password"}

      assert %{title: "New login with the password", body: body} = Notifier.notification(new)
      assert body =~ "At 14:32 CET on 15 December, from a browser reported as Phone (ID "
    end

    # The clock a login is told on must not be one it could set: the new
    # device's own report, or a later device's, does not count. Nor does
    # a report made after the login by a device from before it, which
    # would make Settings say another time than the notice did.
    test "the time of a login is on the clock the user had then, whatever is reported later" do
      at = ~U[2026-12-15 13:32:10.000000Z]
      laptop = logged_in_at(device("Laptop"), at)
      {:ok, _} = Auth.report_time_zone(laptop, "Europe/Vienna")

      new = logged_in_at(device("Phone"), at)
      {:ok, _} = Auth.report_time_zone(new, "Pacific/Kiritimati")
      later = logged_in_at(device("Tablet"), at)
      {:ok, _} = Auth.report_time_zone(later, "America/Los_Angeles")

      assert Auth.login_time(new) == "14:32 CET on 15 December"

      {:ok, _} = Auth.report_time_zone(laptop, "Asia/Tokyo")
      assert Auth.login_time(Repo.get!(Auth.Device, new.id)) == "14:32 CET on 15 December"

      # With no device before it that has said, the configured zone or UTC.
      assert Auth.login_time(laptop) == "13:32 UTC on 15 December"

      # A login from before the zone was kept with it goes by what the
      # devices before it last reported.
      from_before = %{new | login_zone: nil, inserted_at: DateTime.add(at, 1, :hour)}
      assert Auth.login_time(from_before) == "23:32 JST on 15 December"
    end

    test "logins close together are one notification, and the next waits its turn" do
      laptop = subscribed("laptop")
      tasks()

      start_supervised!(
        {Notifier,
         name: :burst_notifier, alert_grace: 100, alert_interval: 400, alert: tells(self())}
      )

      first = subscribed("first")
      second = device("Firefox on Windows")

      assert_receive {:alerted, %{title: "2 new logins"} = notification, to}, 1_000
      assert to.browsers == [laptop.id]

      # The first was logged in when the second logged in.
      assert_receive {:alerted, %{title: "New login with a login link"} = told, to}
      assert to.browsers == [first.id]
      assert told.tag == "login-#{second.id}"

      at = ~S"at \d\d:\d\d UTC on \d+ \w+"

      assert notification.body =~
               ~r/\AIf one was not you, log it out in Settings\. ID #{Auth.short_id(first)} with a login link #{at}, from a browser reported as first\. ID #{Auth.short_id(second)} with a login link #{at}, from a browser reported as Firefox on Windows\.\z/

      sent = System.monotonic_time(:millisecond)
      third = device("Safari on iOS")
      tag = "login-#{third.id}"
      assert_receive {:alerted, %{title: "New login with a login link", tag: ^tag}, to}, 1_000
      assert to.browsers == [laptop.id, first.id]
      assert System.monotonic_time(:millisecond) - sent >= 300
    end

    test "each device is told of the logins it was logged in for, and of no others" do
      now = DateTime.utc_now()

      [laptop, a, between, b, c] =
        for {name, i} <- Enum.with_index(~w(laptop A between B C)),
            do: logged_in_at(device(name), at(now, i * 10))

      # Logged out after A and before B, so it hears of A alone.
      phone = %{laptop | id: Ecto.UUID.generate(), revoked_at: at(now, 25)}

      # In no order, as announcements of logins at the same moment arrive.
      alerts = Notifier.login_alerts([c, a, b], [between, phone, b, laptop, c, a])

      told =
        for %{notification: notification, to: %{apps: ids, browsers: ids}} <- alerts,
            id <- ids,
            into: %{},
            do: {id, {notification.title, notification.tag}}

      assert told == %{
               laptop.id => {"3 new logins", "login-#{a.id}"},
               phone.id => {"New login with a login link", "login-#{a.id}"},
               a.id => {"2 new logins", "login-#{b.id}"},
               between.id => {"2 new logins", "login-#{b.id}"},
               b.id => {"New login with a login link", "login-#{c.id}"}
             }

      # Those told the same share a notification.
      assert length(alerts) == 4
    end

    test "a device logged in between a login found at the start and a new one hears of the new one" do
      old = logged_in_at(device("Old"), at(DateTime.utc_now(), -3_600))
      between = subscribed("between")
      Auth.mark_alerted([between])
      tasks()

      start_supervised!(
        {Notifier,
         name: :mixed_notifier,
         replay: true,
         alert_grace: 200,
         alert_interval: 0,
         alert: tells(self())}
      )

      new = device("New")
      tag = "login-#{new.id}"
      assert_receive {:alerted, %{tag: ^tag}, %{browsers: ids}}, 1_000
      assert ids == [between.id]
      assert eventually(fn -> alerted?(new) end)
      # Nobody was there for it, so nobody has been told of it.
      refute alerted?(old)
    end

    test "a browser logged out before a login is told nothing of it" do
      laptop = subscribed("laptop")
      out = subscribed("out")
      test = self()
      tasks()
      push_service(test)
      start_supervised!({Notifier, name: :out_notifier, alert_grace: 200, alert_interval: 0})

      first = device("First")
      :ok = Auth.revoke_device(out.id)
      second = device("Second")

      assert_receive {:pushed, "/out"}, 5_000
      assert_receive {:pushed, "/laptop"}, 5_000

      [%{notification: told}] =
        Notifier.login_alerts([first, second], [Repo.get!(Auth.Device, out.id)])

      assert told.tag == "login-#{first.id}"
      refute told.body =~ Auth.short_id(second)
      assert laptop.id != out.id
    end

    # What names the browsers gave can be long, and a login can be one of
    # many: the IDs, which find a login in Settings, are never cut.
    test "a notice of several logins has the IDs it names whole, and counts the rest" do
      logins = for i <- 1..3, do: device("Chrome on Windows #{i}")
      %{title: "3 new logins", body: body} = Notifier.notification(logins)
      for login <- logins, do: assert(body =~ "ID #{Auth.short_id(login)} with a login link at ")
      assert String.length(body) <= 300

      long = for _ <- 1..5, do: device(String.duplicate("x", 80))
      %{title: "5 new logins", body: body} = Notifier.notification(long)
      for login <- Enum.take(long, 3), do: assert(body =~ "ID #{Auth.short_id(login)} ")
      assert body =~ ~r/ And 2 more, listed there\.\z/
      assert String.length(body) <= 300
    end

    # The words of a login take queries and masking. A batch puts each
    # login in words at most a few times, however many there are.
    test "a large batch does not take work that grows with its square" do
      now = DateTime.utc_now()

      logins =
        for i <- 1..60 do
          %Auth.Device{
            id: Ecto.UUID.generate(),
            name: "Chrome",
            method: "password",
            inserted_at: at(now, i),
            login_seq: 1_000 + i
          }
        end

      test = self()

      :telemetry.attach(
        "login-queries",
        [:joseph, :repo, :query],
        fn _, _, _, _ -> if self() == test, do: send(test, :query) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("login-queries") end)
      assert [_ | _] = alerts = Notifier.login_alerts(logins, logins)
      assert length(alerts) == 59
      # Three named in each of 59, where naming all took 1,770.
      assert count(:query) in 1..(3 * 59)
    end

    test "a login is marked as told of once every device has been, and not before" do
      laptop = subscribed("laptop")
      test = self()
      tasks()

      start_supervised!(
        {Notifier,
         name: :marking_notifier,
         alert_grace: 0,
         alert_interval: 0,
         alert_retries: [20],
         alert: fn _notification, to ->
           send(test, {:asked, self(), to})
           receive do: ({:answer, left} -> left)
         end}
      )

      phone = device("Phone")
      ids = [laptop.id]
      assert_receive {:asked, task, %{apps: ^ids, browsers: ^ids}}
      refute alerted?(phone)

      # The app has it and the browser does not: the browser is tried again.
      send(task, {:answer, %{apps: [], browsers: ids, told: true}})
      assert_receive {:asked, task, %{apps: [], browsers: ^ids}}
      refute alerted?(phone)

      # A task that dies says nothing of what it sent, so it is all sent again.
      Process.exit(task, :kill)
      assert_receive {:asked, task, %{apps: [], browsers: ^ids}}
      refute alerted?(phone)

      send(task, {:answer, %{apps: [], browsers: [], told: false}})
      assert eventually(fn -> alerted?(phone) end)
      refute_receive {:asked, _, _}, 100
      assert phone.id not in Enum.map(Auth.unalerted_logins(), & &1.id)
    end

    # The hourly look may not have come to it yet, so nothing says it is
    # logged out but the time it was last used.
    test "a browser that was not used for 30 days is not told of a login" do
      expired = subscribed("expired")
      laptop = subscribed("laptop")
      Joseph.DeviceHelpers.unused(expired)
      Joseph.DeviceHelpers.almost_unused(laptop)
      expired = Joseph.Repo.reload!(expired)
      laptop = Joseph.Repo.reload!(laptop)
      phone = device("Phone")

      refute Auth.there_for?(expired, phone)
      assert Auth.there_for?(laptop, phone)
      assert [%{id: id}] = Auth.there_for([phone], [expired.id, laptop.id])
      assert id == laptop.id
      refute phone.id in Enum.map(Auth.unalerted_logins([expired.id]), & &1.id)
      assert phone.id in Enum.map(Auth.unalerted_logins([laptop.id]), & &1.id)
    end

    # Marked, it would never be told of again. The next session shows it
    # (`Joseph.Auth.unseen_logins/1`).
    test "a login with nobody to tell is not marked as told of" do
      tasks()

      start_supervised!(
        {Notifier, name: :alone_notifier, alert_grace: 0, alert_interval: 0, alert: tells(self())}
      )

      only = device("Only")
      assert eventually(fn -> idle?(:alone_notifier) end)
      refute_received {:alerted, _, _}
      refute alerted?(only)
      assert Enum.map(Auth.unseen_logins(device("Next")), & &1.id) == [only.id]
    end

    test "a login every push service refused for good is not marked as told of" do
      _laptop = subscribed("laptop")
      tasks()
      push_service(self(), 410)
      start_supervised!({Notifier, name: :gone_notifier, alert_grace: 0, alert_interval: 0})

      intruder = device("Intruder")
      assert_receive {:pushed, "/laptop"}, 1_000
      assert eventually(fn -> idle?(:gone_notifier) end)
      refute alerted?(intruder)
      assert intruder.id in Enum.map(Auth.unseen_logins(device("Next")), & &1.id)
    end

    # The user's browser loses its cookie, or is logged out by whoever
    # logged in, and logs in again before the notice goes. The browser
    # keeps its subscription, and with it the place of its old record.
    for revoked? <- [false, true] do
      @tag revoked: revoked?
      test "a login made just before the user logs in again is told to them (logged out: #{revoked?})",
           %{revoked: revoked?} do
        user = device("Chrome on Linux")
        chrome = browser()
        :ok = Push.subscribe(user, subscription(chrome, "https://push.example/user"))
        push_service(self())
        tasks()
        start_supervised!({Notifier, name: :again_notifier, alert_grace: 300, alert_interval: 0})

        intruder = device("Chrome on Windows")
        if revoked?, do: :ok = Auth.revoke_device(user.id)
        again = device("Chrome on Linux")
        :ok = Push.subscribe(again, subscription(chrome, "https://push.example/user"))

        assert_receive {:pushed, "/user"}, 2_000
        assert eventually(fn -> alerted?(intruder) end)
        # Its own login is told to nobody, there being nobody else.
        refute alerted?(again)

        reached = [Repo.get!(Auth.Device, again.id)]

        assert [%{notification: %{tag: tag}}] =
                 Notifier.login_alerts([intruder, again], reached)

        assert tag == "login-#{intruder.id}"
      end
    end

    # The user's browser was logged out, and the login came while it was:
    # neither of its records was there for it.
    test "a browser that logs in again is not told of a login made while it was logged out" do
      user = device("Chrome on Linux")
      chrome = browser()
      :ok = Push.subscribe(user, subscription(chrome, "https://push.example/user"))
      _laptop = subscribed("laptop")
      push_service(self())
      tasks()
      start_supervised!({Notifier, name: :gap_notifier, alert_grace: 300, alert_interval: 0})

      :ok = Auth.revoke_device(user.id)
      intruder = device("Chrome on Windows")
      again = device("Chrome on Linux")
      :ok = Push.subscribe(again, subscription(chrome, "https://push.example/user"))

      assert_receive {:pushed, "/laptop"}, 2_000
      assert eventually(fn -> alerted?(intruder) end)
      refute_received {:pushed, "/user"}

      again = Repo.get!(Auth.Device, again.id)
      refute Auth.there_for?(again, intruder)
      assert again.place_seq == user.login_seq
      # Nor does its page show it, as somebody was told of it.
      refute intruder.id in Enum.map(Auth.unseen_logins(again), & &1.id)
    end

    # The browser held the place of its older record, which was logged in
    # at the login, so its page shows it as a push would have told it,
    # though another device has been told of it, unless the older record's
    # page had shown it.
    for seen? <- [false, true] do
      @tag seen: seen?
      test "a browser that logs in again is shown a login made while it was there (seen: #{seen?})",
           %{seen: seen?} do
        user = device("Chrome on Linux")
        chrome = browser()
        :ok = Push.subscribe(user, subscription(chrome, "https://push.example/user"))
        intruder = device("Chrome on Windows")
        :ok = Auth.mark_alerted([user, intruder])
        if seen?, do: :ok = Auth.logins_seen(user, [intruder.id])
        :ok = Auth.revoke_device(user.id)
        again = device("Chrome on Linux")
        :ok = Push.subscribe(again, subscription(chrome, "https://push.example/user"))

        again = Repo.get!(Auth.Device, again.id)
        assert Auth.there_for?(again, intruder)
        shown = Enum.map(Auth.unseen_logins(again), & &1.id)
        assert intruder.id in shown == not seen?
      end
    end

    test "a notice that waits for a push service follows a browser that logs in again" do
      user = device("Chrome on Linux")
      chrome = browser()
      :ok = Push.subscribe(user, subscription(chrome, "https://push.example/user"))
      {:ok, status} = Agent.start_link(fn -> 503 end)
      push_service(self(), fn _path -> Agent.get(status, & &1) end)
      tasks()

      start_supervised!(
        {Notifier, name: :moved_notifier, alert_grace: 0, alert_interval: 0, alert_retries: [300]}
      )

      intruder = device("Chrome on Windows")
      assert_receive {:pushed, "/user"}, 1_000
      again = device("Chrome on Linux")
      :ok = Push.subscribe(again, subscription(chrome, "https://push.example/user"))
      Agent.update(status, fn _ -> 201 end)

      assert_receive {:pushed, "/user"}, 2_000
      assert eventually(fn -> alerted?(intruder) end)
    end

    # The other device took it, so the replan's lookup is never reached.
    test "a notice that waits follows a browser that logs in again when another device has it" do
      _laptop = subscribed("laptop")
      user = device("Chrome on Linux")
      chrome = browser()
      :ok = Push.subscribe(user, subscription(chrome, "https://push.example/user"))
      {:ok, status} = Agent.start_link(fn -> 503 end)

      push_service(self(), fn
        "/user" -> Agent.get(status, & &1)
        _ -> 201
      end)

      tasks()

      start_supervised!(
        {Notifier,
         name: :followed_notifier, alert_grace: 0, alert_interval: 0, alert_retries: [300]}
      )

      intruder = device("Chrome on Windows")
      assert_receive {:pushed, "/laptop"}, 1_000
      assert_receive {:pushed, "/user"}, 1_000
      again = device("Chrome on Linux")
      :ok = Push.subscribe(again, subscription(chrome, "https://push.example/user"))
      Agent.update(status, fn _ -> 201 end)

      assert_receive {:pushed, "/user"}, 2_000
      assert eventually(fn -> alerted?(intruder) end)
    end

    test "a device's subscription that took the notice is not sent it again with one that waits" do
      laptop = subscribed("laptop")
      :ok = Push.subscribe(laptop, subscription(browser(), "https://push.example/laptop-too"))
      {:ok, down} = Agent.start_link(fn -> true end)
      tasks()

      push_service(self(), fn
        "/laptop-too" -> if Agent.get_and_update(down, &{&1, false}), do: 503, else: 201
        _ -> 201
      end)

      start_supervised!(
        {Notifier,
         name: :sibling_notifier, alert_grace: 0, alert_interval: 0, alert_retries: [50]}
      )

      phone = device("Phone")
      assert eventually(fn -> alerted?(phone) end)
      assert eventually(fn -> idle?(:sibling_notifier) end)
      assert count({:pushed, "/laptop-too"}) == 2
      assert count({:pushed, "/laptop"}) == 1
    end

    # The first is the device that logged in before the second, so it is
    # told of the second, and nobody is there to be told of the first.
    test "a batch that looks again for whom to tell does not tell again what it told" do
      tasks()
      {:ok, down} = Agent.start_link(fn -> true end)

      push_service(self(), fn
        "/first" -> if Agent.get_and_update(down, &{&1, false}), do: 503, else: 201
        _ -> 201
      end)

      start_supervised!(
        {Notifier,
         name: :replan_notifier, alert_grace: 200, alert_interval: 0, alert_retries: [50]}
      )

      first = subscribed("first")
      second = device("second")
      assert eventually(fn -> alerted?(second) end)
      assert eventually(fn -> idle?(:replan_notifier) end)
      refute alerted?(first)
      assert count({:pushed, "/first"}) == 2
    end

    # The laptop has yet to be told of the first login when the second is
    # planned, so the second waits for it, and its app, which has the
    # first, is told at once.
    test "a device is not told of a login before an earlier one that it waits for" do
      laptop = subscribed("laptop")
      test = self()
      tasks()

      start_supervised!(
        {Notifier,
         name: :order_notifier,
         alert_grace: 0,
         alert_interval: 0,
         alert_retries: [300],
         alert: fn notification, to ->
           send(test, {:asked, self(), notification.tag, to})
           receive do: ({:answer, left} -> left)
         end}
      )

      ids = [laptop.id]
      first = device("First")
      first_tag = "login-#{first.id}"
      assert_receive {:asked, task, ^first_tag, %{apps: ^ids, browsers: ^ids}}
      send(task, {:answer, %{apps: [], browsers: ids, told: true}})

      second = device("Second")
      second_tag = "login-#{second.id}"
      assert_receive {:asked, task, ^second_tag, %{apps: ^ids, browsers: []}}
      send(task, {:answer, %{apps: [], browsers: [], told: true}})

      assert_receive {:asked, task, ^first_tag, %{apps: [], browsers: ^ids}}, 1_000
      send(task, {:answer, %{apps: [], browsers: [], told: true}})
      assert_receive {:asked, task, ^second_tag, %{apps: [], browsers: ^ids}}, 1_000
      send(task, {:answer, %{apps: [], browsers: [], told: true}})

      assert eventually(fn -> alerted?(first) and alerted?(second) end)
      refute_receive {:asked, _, _, _}, 100
    end

    # After a day the server tries less often, and does not take the login
    # for told.
    test "a login nobody could be told of in a day is not marked, and is told of later" do
      _laptop = subscribed("laptop")
      Auth.mark_alerted(Repo.all(Auth.Device))
      {:ok, status} = Agent.start_link(fn -> 503 end)
      push_service(self(), fn _path -> Agent.get(status, & &1) end)
      tasks()

      start_supervised!(
        {Notifier,
         name: :day_notifier,
         alert_grace: 0,
         alert_interval: 0,
         alert_retries: [10],
         alert_for: 50}
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(self(), {:login, device("Intruder")})
          assert eventually(fn -> idle?(:day_notifier) end)
        end)

      assert_received {:login, intruder}
      assert log =~ "Nobody could be told in a day of the logins #{Auth.short_id(intruder)}"
      refute alerted?(intruder)

      # Each look for such logins, once an hour, tries once.
      count({:pushed, "/laptop"})
      send(:day_notifier, :replay)
      assert_receive {:pushed, "/laptop"}, 1_000
      refute_receive {:pushed, "/laptop"}, 100
      refute alerted?(intruder)

      Agent.update(status, fn _ -> 201 end)
      send(:day_notifier, :replay)
      assert eventually(fn -> alerted?(intruder) end)
    end

    # A server whose devices have no notifications has every login it
    # ever had untold, and pages to show them; the hourly look for logins
    # to tell loads none of them.
    test "the look for untold logins loads none that no notification could tell" do
      for name <- ~w(One Two Three), do: device(name)
      tasks()
      test = self()

      :telemetry.attach(
        "replay-queries",
        [:joseph, :repo, :query],
        fn _, _, metadata, _ ->
          with %{source: "devices", result: {:ok, %{num_rows: rows}}} when rows > 0 <- metadata,
               do: send(test, {:devices_loaded, rows})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("replay-queries") end)
      start_supervised!({Notifier, name: :page_only_notifier, replay: true, alert: tells(test)})
      assert eventually(fn -> idle?(:page_only_notifier) end)
      refute_received {:devices_loaded, _}

      # With a device to tell, only what it could be told of: logged in
      # after it, and not shown on its page.
      laptop = subscribed("laptop")
      shown = device("Shown")
      untold = device("Untold")
      :ok = Auth.logins_seen(laptop, Enum.map(Auth.unseen_logins(laptop), & &1.id) -- [untold.id])
      assert Enum.map(Auth.unalerted_logins([laptop.id]), & &1.name) == ["Untold"]
      assert Auth.unalerted_logins([]) == []
      assert untold.id in Enum.map(Auth.unalerted_logins(), & &1.id)
    end

    # Such as a user who turns notifications on for the first time, on a
    # device whose pages have shown the logins since.
    test "a login found later is not told to a device whose page has shown it" do
      laptop = subscribed("laptop")
      tablet = subscribed("tablet")
      Auth.mark_alerted([laptop, tablet])
      seen = device("Seen")
      :ok = Auth.logins_seen(laptop, [tablet.id, seen.id])
      tasks()

      start_supervised!(
        {Notifier,
         name: :seen_notifier,
         replay: true,
         alert_grace: 0,
         alert_interval: 0,
         alert: tells(self())}
      )

      assert_receive {:alerted, _, %{browsers: ids}}, 1_000
      assert ids == [tablet.id]
    end

    test "a push service that is down is tried until it takes the notice, and the others once" do
      _laptop = subscribed("laptop")
      _tablet = subscribed("tablet")
      {:ok, down} = Agent.start_link(fn -> true end)
      tasks()

      push_service(self(), fn path ->
        if path == "/laptop" and Agent.get(down, & &1), do: 503, else: 201
      end)

      start_supervised!(
        {Notifier, name: :down_notifier, alert_grace: 0, alert_interval: 0, alert_retries: [20]}
      )

      phone = device("Phone")
      assert_receive {:pushed, "/tablet"}, 5_000
      for _ <- 1..3, do: assert_receive({:pushed, "/laptop"}, 5_000)
      refute alerted?(phone)

      Agent.update(down, fn _ -> false end)
      assert eventually(fn -> alerted?(phone) end)
      refute_received {:pushed, "/tablet"}
    end

    test "a push service that never finishes its answer keeps the notice from no other device" do
      Application.put_env(:joseph, :push_send_within, 200)
      on_exit(fn -> Application.delete_env(:joseph, :push_send_within) end)
      for name <- ~w(hangs laptop), do: subscribed(name)
      {:ok, hangs} = Agent.start_link(fn -> true end)
      tasks()

      push_service(self(), fn path ->
        if path == "/hangs" and Agent.get_and_update(hangs, &{&1, false}),
          do: Process.sleep(:infinity),
          else: 201
      end)

      start_supervised!(
        {Notifier, name: :hung_notifier, alert_grace: 0, alert_interval: 0, alert_retries: [20]}
      )

      phone = device("Phone")
      assert_receive {:pushed, "/hangs"}, 1_000
      assert_receive {:pushed, "/laptop"}, 1_000
      # Once more to the one that hung, and to it alone.
      assert_receive {:pushed, "/hangs"}, 2_000
      assert eventually(fn -> alerted?(phone) end)
      refute_received {:pushed, "/laptop"}
    end

    test "a notice that could not start is sent when it can" do
      _laptop = subscribed("laptop")

      start_supervised!(
        {Notifier,
         name: :waiting_notifier,
         alert_grace: 0,
         alert_interval: 0,
         alert_retries: [50],
         alert: tells(self())}
      )

      # Nothing runs tasks yet.
      phone = device("Phone")
      refute_receive {:alerted, _, _}, 100
      refute alerted?(phone)

      tasks()
      assert_receive {:alerted, _, _}, 1_000
      assert eventually(fn -> alerted?(phone) end)
    end

    test "a notice that cannot start does not keep the notifier from its other work" do
      _laptop = subscribed("laptop")

      start_supervised!(
        {Notifier,
         name: :stuck_notifier,
         alert_grace: 0,
         alert_interval: 0,
         alert_retries: [60_000],
         alert: tells(self())}
      )

      # Nothing runs tasks, so the notice is put off, once.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          _phone = device("Phone")

          assert eventually(fn ->
                   state = :sys.get_state(:stuck_notifier, 2_000)
                   state.batches != %{} and state.ready == [] and state.sending == %{}
                 end)
        end)

      assert length(String.split(log, "did not start")) == 2
    end

    # A server that stopped between the login and the notice tells of it
    # when it starts again, and not of what it had told.
    test "a login not told of before a restart is told of when the notifier starts" do
      subscribed("laptop") |> List.wrap() |> Auth.mark_alerted()
      told = device("Told")
      Auth.mark_alerted([told])
      # The server was off for two days.
      missed = logged_in_at(device("Missed"), DateTime.add(DateTime.utc_now(), -48, :hour))

      Repo.update_all(from(d in Auth.Device, where: d.name == "laptop"),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -72, :hour)]
      )

      tasks()

      start_supervised!(
        {Notifier,
         name: :replaying_notifier,
         replay: true,
         alert_grace: 0,
         alert_interval: 0,
         alert: tells(self())}
      )

      tag = "login-#{missed.id}"
      assert_receive {:alerted, %{tag: ^tag}, _}
      refute_receive {:alerted, _, _}, 100
      assert eventually(fn -> alerted?(missed) end)

      # Without the option, as the tests' notifiers start, nothing is replayed.
      Repo.update_all(from(d in Auth.Device, where: d.id == ^missed.id), set: [alerted_at: nil])

      start_supervised!(
        {Notifier, name: :quiet_notifier, alert_grace: 0, alert: tells(self())},
        id: :quiet
      )

      refute_receive {:alerted, _, _}, 100
    end

    test "logins not told of are looked for again when the database did not answer" do
      _laptop = subscribed("laptop")
      Auth.mark_alerted(Repo.all(Auth.Device))
      missed = device("Missed")
      tasks()
      # A column the scan reads is gone for a moment.
      Repo.query!("ALTER TABLE devices RENAME COLUMN alerted_at TO away")

      notifier =
        {Notifier,
         name: :scanning_notifier,
         replay: true,
         alert_grace: 0,
         alert_interval: 0,
         alert: tells(self())}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          start_supervised!(notifier)
          :sys.get_state(:scanning_notifier)
        end)

      Repo.query!("ALTER TABLE devices RENAME COLUMN away TO alerted_at")
      assert log =~ "Logins not told of before were not looked for"

      # It asked to be woken again, which the test does not wait for.
      send(:scanning_notifier, :replay)
      assert_receive {:alerted, _, _}, 1_000
      assert eventually(fn -> alerted?(missed) end)
    end

    test "a new device is told to the others at once, even while a page is in use" do
      test = self()
      laptop = subscribed("laptop")
      tasks()

      # A page of the laptop's, on screen and just used.
      {:ok, _} = JosephWeb.Presence.track_page(laptop.id, "dashboard")
      JosephWeb.Presence.report_activity(laptop.id, true, 0)
      assert {:active, ["dashboard"], _until} = JosephWeb.Presence.activity()

      start_supervised!(
        {Notifier,
         name: :present_notifier,
         alert_grace: 0,
         deliver: fn notification, _seen_in -> send(test, {:delivered, notification}) end,
         alert: tells(test)}
      )

      phone = device("Phone")
      tag = "login-#{phone.id}"
      assert_receive {:alerted, %{title: "New login with a login link", tag: ^tag}, _}
    end

    test "the others get it by Web Push, and the new device does not" do
      laptop = device("Laptop")
      browser = browser()
      :ok = Push.subscribe(laptop, subscription(browser, "https://push.example/laptop"))
      test = self()

      Req.Test.set_req_test_to_shared()

      Req.Test.stub(Push, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:pushed, conn.request_path, body})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      tasks()
      start_supervised!({Notifier, name: :pushing_notifier, alert_grace: 200})

      # The new device subscribes the moment it is in, as a browser that
      # was logged out and still has its subscription would.
      Auth.subscribe()
      link = Auth.create_login_link()

      spawn_link(fn ->
        Auth.subscribe()
        send(test, :watching)

        receive do
          {:device_logged_in, new} ->
            :ok = Push.subscribe(new, subscription(browser(), "https://push.example/new"))
        end
      end)

      assert_receive :watching
      {:ok, _new, _} = Auth.log_in_with_code(link.code, "Joseph app on Android")

      assert_receive {:pushed, "/laptop", body}, 5_000

      assert %{
               "title" => "New login with a login code",
               "body" => "At " <> _,
               "url" => "/?settings=1"
             } = body |> decrypt(browser) |> Jason.decode!()

      refute_receive {:pushed, "/new", _}, 200
    end

    # The new login logs the others out at once. They are told all the
    # same: they were logged in when it logged in.
    test "a device logged out straight after the login is still told" do
      laptop = subscribed("laptop")
      push_service(self())
      tasks()
      start_supervised!({Notifier, name: :revoked_notifier, alert_grace: 200})

      intruder = device("Laptop")
      :ok = Auth.revoke_device(laptop.id)

      assert_receive {:pushed, "/laptop"}, 5_000
      refute intruder.id == laptop.id
    end

    # A browser that lost its cookie logs in again as a new device, and
    # still has the subscription its old device record holds. Its first
    # page claims it (JosephWeb.Auth), and it is not told of itself.
    test "a browser that logged in again and claimed its subscription is not told of itself" do
      old = device("Chrome on Linux")
      chrome = browser()
      :ok = Push.subscribe(old, subscription(chrome, "https://push.example/same-browser"))
      _laptop = subscribed("laptop")
      push_service(self())
      tasks()
      start_supervised!({Notifier, name: :claim_notifier, alert_grace: 300})

      again = device("Chrome on Linux")

      :ok =
        Push.subscribe(again, subscription(chrome, "https://push.example/same-browser"))

      assert_receive {:pushed, "/laptop"}, 5_000
      refute_receive {:pushed, "/same-browser"}, 200
    end

    test "a permission request is a notification that opens the session" do
      {:ok, session} = Joseph.Sessions.create_session(%{kind: "worker", name: "builder"})

      event = %Joseph.Sessions.Event{
        session_id: session.id,
        seq: 7,
        type: "permission_requested",
        payload: %{tool_name: "Bash"}
      }

      assert %{title: "builder needs your decision", body: "It wants to run a shell command."} =
               notification = Notifier.notification(event)

      assert notification.url == "/sessions/#{session.id}"
    end

    test "a permission request says what the tool is for in the server's own words" do
      {:ok, session} = Joseph.Sessions.create_session(%{kind: "worker", name: "builder"})

      body = fn payload ->
        %Joseph.Sessions.Event{
          session_id: session.id,
          seq: 8,
          type: "permission_requested",
          payload: payload
        }
        |> Notifier.notification()
        |> Map.fetch!(:body)
      end

      known = [
        {"Bash", "It wants to run a shell command."},
        {"exec_command", "It wants to run a shell command."},
        {"shell", "It wants to run a shell command."},
        {"apply_patch", "It wants to apply a patch."},
        {"Edit", "It wants to edit a file."},
        {"edit", "It wants to edit a file."},
        {"WebFetch", "It wants to fetch a web page."},
        {"external_directory", "It wants to reach a folder outside its workspace."},
        {"mcp__joseph__report_progress", "It wants to use Joseph's report_progress tool."},
        {"joseph_complete_task", "It wants to use Joseph's complete_task tool."}
      ]

      for {tool, expected} <- known do
        assert body.(%{tool_name: tool, tool_input: %{command: "git push"}}) == expected
        assert body.(%{"tool_name" => tool}) == expected
      end

      unknown = [
        "mcp__alba__get_ticket",
        "mcp__joseph__not_a_joseph_tool",
        "joseph_",
        "Path permission needed",
        "bash ",
        nil,
        42
      ]

      for tool <- unknown do
        assert body.(%{"tool_name" => tool, "tool_input" => %{"id" => "A-1"}}) ==
                 "It wants to use a tool."
      end

      assert body.(%{"tool_name" => "Path permission needed", "screen" => true}) ==
               "It is waiting at a permission prompt."
    end

    test "nothing of a permission request reaches the notification: no name, value or title" do
      {:ok, session} = Joseph.Sessions.create_session(%{kind: "worker", name: "builder"})

      request = fn tool_name, input, screen? ->
        %Joseph.Sessions.Event{
          session_id: session.id,
          seq: 9,
          type: "permission_requested",
          payload: %{"tool_name" => tool_name, "tool_input" => input, "screen" => screen?}
        }
        |> Notifier.notification()
        |> Map.fetch!(:body)
      end

      secret = "Xq9hunter2tR7"
      token = "Rk7Qw2Lp9Xz4Vb6Nm3Tj8Hc5Gd1Fs0Ya"
      tool = "It wants to use a tool."
      shell = "It wants to run a shell command."

      # Each of these showed its secret, a field's name or a label from
      # outside the server in an earlier round.
      named =
        for name <-
              ~w(cred pin_code code mfa_code recovery_codes login seed_phrase mnemonic cvv value data) do
          {"mcp__vault__put", %{name => secret}, false, tool, [secret, name]}
        end

      cases =
        named ++
          [
            # A field's name that is the secret, in a map and in JSON.
            {"mcp__db__connect", %{"hunter2" => "x"}, false, tool, ["hunter2", "connect"]},
            {"mcp__db__connect", Jason.encode!(%{"hunter2" => "x"}), false, tool,
             ["hunter2", "connect"]},
            {"mcp__db__connect", Jason.encode!(Jason.encode!(%{"hunter2" => "x"})), false, tool,
             ["hunter2"]},
            # The secret in the tool's name, which the MCP server chose.
            {"mcp__db__hunter2", %{}, false, tool, ["hunter2"]},
            {"mcp__hunter2__connect", %{}, false, tool, ["hunter2", "connect"]},
            {"joseph_hunter2", %{}, false, tool, ["hunter2"]},
            # A Copilot title, which Copilot writes, with its message.
            {"connect (hunter2)", %{"message" => secret}, false, tool, ["hunter2", "connect"]},
            {"Path permission needed: hunter2", %{"message" => "cat #{secret}"}, true,
             "It is waiting at a permission prompt.", ["hunter2", "Path"]},
            {"mcp__pay__charge", %{"card_number" => "4111111111111111"}, false, tool,
             ["4111", "card_number", "charge"]},
            # Commands whose secret has no telling name.
            {"Bash", %{"command" => "echo #{secret} | sudo -S apt-get install nginx"}, false,
             shell, [secret]},
            {"Bash", %{"command" => "htpasswd -b /etc/nginx/.htpasswd admin #{secret}"}, false,
             shell, [secret]},
            {"Bash", %{"command" => "gh secret set API_KEY --body #{secret}"}, false, shell,
             [secret]},
            # A Bearer token split across Codex's arguments.
            {"exec_command",
             %{"cmd" => ["curl", "-H", "Authorization: Bearer", token, "https://x.test"]}, false,
             shell, [token]},
            # A plain string and nested prose.
            {"mcp__db__connect", "connect as admin with #{secret}", false, tool, [secret]},
            {"mcp__db__query", %{"options" => %{"note" => "the password is #{secret}"}}, false,
             tool, [secret, "options"]}
          ]

      for {tool_name, input, screen?, expected, leaks} <- cases do
        body = request.(tool_name, input, screen?)

        for leak <- leaks do
          refute body =~ leak, "#{tool_name} #{inspect(input)} gave #{inspect(body)}"
        end

        assert body == expected
      end
    end

    test "a permission request reaches the browser as the fixed label, decrypted" do
      browser = browser()
      :ok = Push.subscribe(device(), subscription(browser))
      {:ok, session} = Joseph.Sessions.create_session(%{kind: "worker", name: "builder"})
      test = self()

      Req.Test.stub(Push, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:pushed, body})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      cases = [
        {%{"tool_name" => "mcp__db__connect", "tool_input" => %{"hunter2" => "x"}},
         "It wants to use a tool."},
        {%{
           "tool_name" => "connect (hunter2)",
           "tool_input" => %{"message" => "cat hunter2"},
           "screen" => true
         }, "It is waiting at a permission prompt."}
      ]

      for {payload, expected} <- cases do
        notification =
          Notifier.notification(%Joseph.Sessions.Event{
            session_id: session.id,
            seq: 12,
            type: "permission_requested",
            payload: payload
          })

        assert Push.to_browsers(notification) == 1
        assert_received {:pushed, body}
        text = decrypt(body, browser)
        refute text =~ "hunter2"
        assert %{"body" => ^expected} = Jason.decode!(text)
      end
    end

    test "other events are not" do
      for type <- ~w(status_changed progress task_completed input_queued) do
        assert Notifier.notification(%Joseph.Sessions.Event{type: type, payload: %{}}) == nil
      end
    end
  end
end
