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
      assert conn.host == "push.example"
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

    test "can go to every device but one" do
      first = device("First")
      second = device("Second")
      :ok = Push.subscribe(first, subscription(browser(), "https://push.example/first"))
      :ok = Push.subscribe(second, subscription(browser(), "https://push.example/second"))
      test = self()

      Req.Test.stub(Push, fn conn ->
        send(test, {:pushed, conn.request_path})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      assert Push.notify(%{title: "x"}, except: second) == 1
      assert_received {:pushed, "/first"}
      refute_received {:pushed, "/second"}

      assert Push.notify(%{title: "x"}, except: [first, second]) == 0
    end

    test "can go to the devices logged in at a time, even one logged out since" do
      before = device("Before")
      after_ = device("After")
      :ok = Push.subscribe(before, subscription(browser(), "https://push.example/before"))
      :ok = Push.subscribe(after_, subscription(browser(), "https://push.example/after"))
      :ok = Auth.revoke_device(before.id)
      test = self()

      Req.Test.stub(Push, fn conn ->
        send(test, {:pushed, conn.request_path})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      assert Push.notify(%{title: "x"}, logged_in_at: before.inserted_at) == 1
      assert_received {:pushed, "/before"}
      refute_received {:pushed, "/after"}

      # And now, as without the option, only the one still logged in.
      assert Push.notify(%{title: "x"}) == 1
      assert_received {:pushed, "/after"}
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
      test = self()

      start_supervised!(
        {Notifier,
         name: :new_device_notifier,
         alert_grace: 0,
         alert_interval: 0,
         deliver: fn notification, _seen_in -> send(test, {:delivered, notification}) end,
         alert: fn notification, to -> send(test, {:alerted, notification, to}) end}
      )

      link = Auth.create_login_link()
      {:ok, new, device_token} = Auth.log_in_with_code(link.code, "Chrome on Linux")

      assert_receive {:alerted, notification, [except: [%Auth.Device{id: id}], logged_in_at: _]}
      assert id == new.id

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

    test "the time of a new device's login is on the user's clock when a browser has said where" do
      laptop = logged_in_at(device("Laptop"), ~U[2026-12-01 09:00:00.000000Z])
      {:ok, _} = Auth.report_time_zone(laptop, "Europe/Vienna")

      new = %{device("Phone") | inserted_at: ~U[2026-12-15 13:32:10.000000Z], method: "password"}

      assert %{title: "New login with the password", body: body} = Notifier.notification(new)
      assert body =~ "At 14:32 CET on 15 December, from a browser reported as Phone (ID "
    end

    # The clock a login is told on must not be one it could set: the new
    # device's own report, or a later device's, does not count.
    test "the time of a login is not on a clock the new device or a later one reported" do
      laptop = logged_in_at(device("Laptop"), ~U[2026-12-01 09:00:00.000000Z])
      {:ok, _} = Auth.report_time_zone(laptop, "Europe/Vienna")

      new = logged_in_at(device("Phone"), ~U[2026-12-15 13:32:10.000000Z])
      {:ok, _} = Auth.report_time_zone(new, "Pacific/Kiritimati")
      later = logged_in_at(device("Tablet"), ~U[2026-12-15 13:40:00.000000Z])
      {:ok, _} = Auth.report_time_zone(later, "America/Los_Angeles")

      assert Auth.login_time(new) == "14:32 CET on 15 December"

      # With no device before it that has said, the configured zone or UTC.
      assert Auth.login_time(laptop) == "09:00 UTC on 1 December"
    end

    test "logins close together are one notification, and the next waits its turn" do
      test = self()

      start_supervised!(
        {Notifier,
         name: :burst_notifier,
         alert_grace: 100,
         alert_interval: 400,
         alert: fn notification, to -> send(test, {:alerted, notification, to}) end}
      )

      first = device("Chrome on Linux")
      second = device("Firefox on Windows")

      assert_receive {:alerted, notification, [except: [%{id: a}, %{id: b}], logged_in_at: _]},
                     1_000

      assert {a, b} == {first.id, second.id}
      assert notification.title == "2 new logins"

      # The first was logged in when the second logged in.
      assert_receive {:alerted, %{title: "New login with a login link"} = told,
                      [device: %{id: ^a}, logged_in_at: at]}

      assert told.tag == "login-#{b}"
      assert at == second.inserted_at

      assert notification.body =~
               ~r/\AIf one was not you, log it out in Settings\. With a login link at .*, from a browser reported as Chrome on Linux \(ID [0-9a-f]{8}\)\. With a login link at .*, from a browser reported as Firefox on Windows \(ID [0-9a-f]{8}\)\.\z/

      sent = System.monotonic_time(:millisecond)
      third = device("Safari on iOS")

      assert_receive {:alerted, %{title: "New login with a login link"},
                      [except: [%{id: c}], logged_in_at: _]},
                     1_000

      assert c == third.id
      assert System.monotonic_time(:millisecond) - sent >= 300
    end

    test "each new device of a batch is told of those after it, and the others of them all" do
      before = device("Laptop")
      [a, b, c] = for name <- ["A", "B", "C"], do: device(name)

      assert [others, to_a, to_b] = Notifier.login_alerts([a, b, c])

      assert others.notification.title == "3 new logins"
      assert others.to == [except: [a, b, c], logged_in_at: a.inserted_at]

      assert to_a.notification.title == "2 new logins"
      assert to_a.notification.body =~ "reported as B"
      assert to_a.notification.body =~ "reported as C"
      refute to_a.notification.body =~ "reported as A"
      assert to_a.to == [device: a, logged_in_at: b.inserted_at]

      assert to_b.notification.tag == "login-#{c.id}"
      assert to_b.to == [device: b, logged_in_at: c.inserted_at]

      # One device alone is told to the others only.
      assert [%{to: [except: [^before], logged_in_at: _]}] = Notifier.login_alerts([before])
    end

    test "a login is marked as told of once it has been" do
      test = self()

      start_supervised!(
        {Notifier,
         name: :marking_notifier,
         alert_grace: 0,
         alert_interval: 0,
         alert: fn notification, to -> send(test, {:alerted, notification, to}) end}
      )

      phone = device("Phone")
      assert_receive {:alerted, _, [except: [%{id: id}], logged_in_at: _]}
      assert id == phone.id
      assert eventually(fn -> Repo.get!(Auth.Device, phone.id).alerted_at != nil end)
      assert Auth.unalerted_logins() == []
    end

    # A server that stopped between the login and the notice tells of it
    # when it starts again, and not of what it had told or is too old.
    test "a login not told of before a restart is told of when the notifier starts" do
      told = device("Told")
      Auth.mark_alerted([told])
      old = logged_in_at(device("Old"), DateTime.add(DateTime.utc_now(), -25, :hour))
      missed = device("Missed")
      test = self()

      start_supervised!(
        {Notifier,
         name: :replaying_notifier,
         replay: true,
         alert_grace: 0,
         alert_interval: 0,
         alert: fn notification, to -> send(test, {:alerted, notification, to}) end}
      )

      assert_receive {:alerted, notification, [except: [%{id: id}], logged_in_at: _]}
      assert id == missed.id
      assert notification.tag == "login-#{missed.id}"
      refute_receive {:alerted, _, _}, 100

      assert eventually(fn -> Repo.get!(Auth.Device, missed.id).alerted_at != nil end)
      assert Repo.get!(Auth.Device, old.id).alerted_at == nil

      # Without the option, as the tests' notifiers start, nothing is replayed.
      Repo.update_all(from(d in Auth.Device, where: d.id == ^missed.id), set: [alerted_at: nil])

      start_supervised!(
        {Notifier,
         name: :quiet_notifier,
         alert_grace: 0,
         alert: fn notification, to -> send(test, {:alerted, notification, to}) end},
        id: :quiet
      )

      refute_receive {:alerted, _, _}, 100
    end

    test "a new device is told to the others at once, even while a page is in use" do
      test = self()
      laptop = device("Laptop")

      # A page of the laptop's, on screen and just used.
      {:ok, _} = JosephWeb.Presence.track_page(laptop.id, "dashboard")
      JosephWeb.Presence.report_activity(laptop.id, true, 0)
      assert {:active, ["dashboard"], _until} = JosephWeb.Presence.activity()

      start_supervised!(
        {Notifier,
         name: :present_notifier,
         alert_grace: 0,
         deliver: fn notification, _seen_in -> send(test, {:delivered, notification}) end,
         alert: fn notification, to -> send(test, {:alerted, notification, to}) end}
      )

      phone = device("Phone")

      assert_receive {:alerted, %{title: "New login with a login link"},
                      [except: [%Auth.Device{id: id}], logged_in_at: _]}

      assert id == phone.id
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

      start_supervised!({Task.Supervisor, name: Joseph.Push.TaskSupervisor})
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
      laptop = device("Laptop")
      :ok = Push.subscribe(laptop, subscription(browser(), "https://push.example/laptop"))
      test = self()

      Req.Test.set_req_test_to_shared()

      Req.Test.stub(Push, fn conn ->
        send(test, {:pushed, conn.request_path})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      start_supervised!({Task.Supervisor, name: Joseph.Push.TaskSupervisor})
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
      laptop = device("Laptop")
      :ok = Push.subscribe(laptop, subscription(browser(), "https://push.example/laptop"))
      test = self()

      Req.Test.set_req_test_to_shared()

      Req.Test.stub(Push, fn conn ->
        send(test, {:pushed, conn.request_path})
        Plug.Conn.send_resp(conn, 201, "")
      end)

      start_supervised!({Task.Supervisor, name: Joseph.Push.TaskSupervisor})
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
