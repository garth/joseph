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

    test "forgets a subscription the browser has dropped" do
      :ok = Push.subscribe(device(), subscription(browser()))
      Req.Test.stub(Push, &Plug.Conn.send_resp(&1, 410, "gone"))

      assert Push.notify(%{title: "x"}) == 0
      assert Repo.all(Subscription) == []
    end
  end

  describe "Notifier" do
    test "what the coordinator says to the user is a notification" do
      event = %Joseph.Sessions.Event{
        session_id: "s",
        seq: 4,
        type: "user_notified",
        payload: %{"message" => "The task has finished."}
      }

      assert %{title: "Joseph", body: "The task has finished.", url: "/"} =
               Notifier.notification(event)
    end

    test "a permission request is a notification that opens the session" do
      {:ok, session} = Joseph.Sessions.create_session(%{kind: "worker", name: "builder"})

      event = %Joseph.Sessions.Event{
        session_id: session.id,
        seq: 7,
        type: "permission_requested",
        payload: %{tool_name: "Bash"}
      }

      assert %{title: "builder needs your decision", body: "It wants to use Bash."} =
               notification = Notifier.notification(event)

      assert notification.url == "/sessions/#{session.id}"
    end

    test "other events are not" do
      for type <- ~w(status_changed progress task_completed input_queued) do
        assert Notifier.notification(%Joseph.Sessions.Event{type: type, payload: %{}}) == nil
      end
    end
  end
end
