defmodule JosephWeb.LoginControllerTest do
  use JosephWeb.ConnCase

  import ExUnit.CaptureLog

  alias Joseph.Auth

  setup do
    Auth.Throttle.reset()
    :ok
  end

  defp link_token, do: Auth.create_login_link().url |> String.split("/") |> List.last()

  @tag :logged_out
  test "every page sends a browser that is not logged in to the login page", %{conn: conn} do
    for path <- ["/", "/settings", "/sessions/#{Ecto.UUID.generate()}"] do
      assert redirected_to(get(conn, path)) == "/login"
    end
  end

  @tag :logged_out
  test "the login page explains the link, and offers the password only when one is set",
       %{conn: conn} do
    html = conn |> get(~p"/login") |> html_response(200)
    assert html =~ "joseph login"
    refute html =~ "password-form"

    :ok = Auth.set_password("correct horse battery")
    assert conn |> get(~p"/login") |> html_response(200) =~ "password-form"
  end

  @tag :logged_out
  test "a link is used only when the button is pressed", %{conn: conn} do
    token = link_token()

    assert conn |> get(~p"/login/link/#{token}") |> html_response(200) =~ "link-form"
    assert Auth.login_link_valid?(token)

    conn = post(conn, ~p"/login/link", login: %{token: token})
    assert redirected_to(conn) == "/"
    assert [%{method: "link"}] = Auth.list_devices()

    assert conn |> get(~p"/") |> html_response(200) =~ ~s(id="conversation")
  end

  @tag :logged_out
  test "a link that has been used says so", %{conn: conn} do
    token = link_token()
    post(conn, ~p"/login/link", login: %{token: token})

    assert conn |> get(~p"/login/link/#{token}") |> html_response(200) =~ "link-invalid"

    html = build_conn() |> post(~p"/login/link", login: %{token: token}) |> html_response(200)
    assert html =~ "link-invalid"
    assert length(Auth.list_devices()) == 1
  end

  @tag :logged_out
  test "the code from joseph login logs in, for an installed app", %{conn: conn} do
    assert conn |> get(~p"/login") |> html_response(200) =~ "code-form"
    link = Auth.create_login_link()

    wrong = post(conn, ~p"/login/code", login: %{code: "AAAA-AAAA"})
    assert html_response(wrong, 401) =~ "That code does not work"
    assert Auth.list_devices() == []

    right = post(conn, ~p"/login/code", login: %{code: String.downcase(link.code)})
    assert redirected_to(right) == "/"
    assert [%{method: "code"}] = Auth.list_devices()
    assert right |> get(~p"/") |> html_response(200) =~ ~s(id="conversation")
  end

  @tag :logged_out
  test "the password logs in, and a wrong one does not", %{conn: conn} do
    :ok = Auth.set_password("correct horse battery")

    wrong = post(conn, ~p"/login", login: %{password: "nope"})
    assert html_response(wrong, 401) =~ "That is not the password."
    assert Auth.list_devices() == []

    right = post(conn, ~p"/login", login: %{password: "correct horse battery"})
    assert redirected_to(right) == "/"
    assert [%{method: "password"}] = Auth.list_devices()
  end

  @tag :logged_out
  test "too many wrong passwords have to wait", %{conn: conn} do
    :ok = Auth.set_password("correct horse battery")
    for _ <- 1..5, do: post(conn, ~p"/login", login: %{password: "nope"})

    html =
      conn |> post(~p"/login", login: %{password: "correct horse battery"}) |> html_response(401)

    assert html =~ "Too many wrong passwords"
  end

  @tag :logged_out
  test "a throttle that does not answer gets a message to try again shortly", %{conn: conn} do
    :ok = Auth.set_password("correct horse battery")
    link = Auth.create_login_link()
    Joseph.ThrottleHelpers.stop_throttle_answering()

    html =
      conn |> post(~p"/login", login: %{password: "correct horse battery"}) |> html_response(503)

    assert html =~ "Try again shortly"

    html = conn |> post(~p"/login/code", login: %{code: link.code}) |> html_response(503)
    assert html =~ "Try again shortly"
    assert Auth.list_devices() == []
  end

  @tag :logged_out
  test "the manifest is linked by an address the server serves", %{conn: conn} do
    html = conn |> get(~p"/login") |> html_response(200)
    assert html =~ ~s(<link rel="manifest" href="/manifest.webmanifest")

    manifest = conn |> get("/manifest.webmanifest") |> response(200) |> Jason.decode!()
    assert %{"display" => "standalone", "start_url" => "/", "scope" => "/"} = manifest

    for %{"src" => src} <- manifest["icons"], do: assert(response(get(conn, src), 200))
    assert response(get(conn, "/sw.js"), 200)
  end

  test "a logged-in browser skips the login page", %{conn: conn} do
    assert redirected_to(get(conn, ~p"/login")) == "/"
  end

  test "logging out revokes the device", %{conn: conn, device: device} do
    conn = delete(conn, ~p"/logout")
    assert redirected_to(conn) == "/login"
    assert Auth.list_devices() == []
    assert Joseph.Repo.get(Auth.Device, device.id).revoked_at

    assert redirected_to(get(conn, ~p"/")) == "/login"
  end

  test "names the browser from its user agent", %{conn: conn} do
    agent =
      "Mozilla/5.0 (iPhone; CPU iPhone OS 19_0 like Mac OS X) AppleWebKit/605 Version/19.0 Mobile Safari/604"

    assert conn |> put_req_header("user-agent", agent) |> JosephWeb.Auth.device_name() ==
             "Safari on iPhone"

    assert JosephWeb.Auth.device_name(conn) == "Browser"
  end

  test "names the Android app, whose WebView calls itself Chrome", %{conn: conn} do
    webview =
      "Mozilla/5.0 (Linux; Android 17; Pixel 8 Pro Build/BP4A; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/140.0.0.0 Mobile Safari/537.36"

    assert conn |> put_req_header("user-agent", webview) |> JosephWeb.Auth.device_name() ==
             "Chrome on Android"

    assert conn
           |> put_req_header("user-agent", webview <> " JosephAndroid/0.1.0")
           |> JosephWeb.Auth.device_name() == "Joseph app on Android"
  end

  describe "the log" do
    # At debug, which shows the router's line with the parameters too.
    setup do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)
      %{token: "a-made-up-token-that-no-log-may-hold-0123456"}
    end

    @tag :logged_out
    test "has no address of a login link", %{conn: conn, token: token} do
      log =
        capture_log(fn ->
          for path <- [
                "/login/link/#{token}",
                "/login//link/#{token}",
                "/login/%6Cink/#{token}",
                "/Login/Link/#{token}",
                "/login/link/#{token}/more"
              ] do
            try do
              get(conn, path)
            rescue
              Phoenix.Router.NoRouteError -> :ok
            end
          end

          get(conn, ~p"/login")
        end)

      refute log =~ token
      # Every other request is logged as before.
      assert log =~ "GET /login\n"
    end

    @tag :logged_out
    test "has no token or code from the forms", %{conn: conn, token: token} do
      log =
        capture_log(fn ->
          post(conn, ~p"/login/link", login: %{token: token})
          post(conn, ~p"/login/code", login: %{code: "http://localhost/login/link/" <> token})
          post(conn, ~p"/login/code", login: %{code: "ZZZZ-9999"})
        end)

      refute log =~ token
      refute log =~ "ZZZZ-9999"
      assert log =~ "[FILTERED]"
    end
  end

  @tag :logged_out
  test "a login link's page is not stored and keeps its address out of the Referer header",
       %{conn: conn} do
    conn = get(conn, ~p"/login/link/#{link_token()}")
    assert get_resp_header(conn, "referrer-policy") == ["strict-origin"]
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  @tag :logged_out
  test "so does the error page when the link cannot be looked up", %{conn: conn} do
    path = ~p"/login/link/#{link_token()}"
    Joseph.Repo.query!("ALTER TABLE login_links RENAME TO login_links_away")

    {500, headers, _body} = assert_error_sent(500, fn -> get(conn, path) end)
    assert {"referrer-policy", "strict-origin"} in headers
    assert {"cache-control", "no-store"} in headers
  end

  @tag :logged_out
  test "and any other error page under the address", %{conn: conn} do
    path = ~p"/login/link/#{link_token()}"
    json = put_req_header(conn, "accept", "application/json")

    for {status, request} <- [
          {400, fn -> get(conn, path <> "?x=%ff") end},
          {406, fn -> get(json, path) end}
        ] do
      {^status, headers, _body} = assert_error_sent(status, request)
      assert {"referrer-policy", "strict-origin"} in headers
      assert {"cache-control", "no-store"} in headers
    end

    # A path with no route is answered without an exception.
    for conn <- [get(conn, path <> "/more"), put(conn, path)] do
      assert conn.status == 404
      assert get_resp_header(conn, "referrer-policy") == ["strict-origin"]
      assert get_resp_header(conn, "cache-control") == ["no-store"]
    end
  end

  @tag :logged_out
  test "other pages have the usual headers", %{conn: conn} do
    conn = get(conn, ~p"/login")
    assert get_resp_header(conn, "referrer-policy") == ["strict-origin-when-cross-origin"]
    refute get_resp_header(conn, "cache-control") == ["no-store"]
  end

  describe "the QR scanner" do
    # What login_scan.js looks for. It shows the button itself, where there
    # is a camera.
    @tag :logged_out
    test "is on the page with its button hidden, and names its decoder", %{conn: conn} do
      page = conn |> get(~p"/login") |> html_response(200) |> LazyHTML.from_document()
      has? = fn selector -> Enum.count(LazyHTML.query(page, selector)) == 1 end

      assert has?.("#scan-offer[hidden] button#scan-open[type=button]")
      assert has?.("dialog#scan-dialog:not([open])[aria-labelledby=scan-title]")
      for id <- ~w(scan-title scan-video scan-cancel), do: assert(has?.("#scan-dialog ##{id}"))
      assert has?.("#scan-dialog #scan-status[role=status]")
      assert has?.("#scan-dialog button#scan-retry[hidden]")
      assert has?.(~s{#scan-form[action="/login/code"][method=post] input[name="_csrf_token"]})
      assert has?.(~s{#scan-form input#scan-code[type=hidden][name="login[code]"]:not([value])})

      assert [address] =
               page |> LazyHTML.query("#scan-dialog") |> LazyHTML.attribute("data-decoder")

      assert address =~ ~r"^/assets/js/qr_decoder"
      # It is fetched when the scanner opens, and not with the page.
      refute has?.("script[src*=qr_decoder]")
    end

    # The path is what the scanner sends for a login link.
    @tag :logged_out
    test "logs in with what it sends, once", %{conn: conn} do
      code = "/login/link/" <> link_token()

      assert redirected_to(post(conn, ~p"/login/code", login: %{code: code})) == "/"
      assert [%{method: "link"}] = Auth.list_devices()

      again = post(build_conn(), ~p"/login/code", login: %{code: code})
      refute html_response(again, 401) =~ code
      assert length(Auth.list_devices()) == 1
    end

    @tag :logged_out
    test "may use the camera on the login page, with an error on it too", %{conn: conn} do
      policy = &get_resp_header(&1, "permissions-policy")
      :ok = Auth.set_password("correct horse battery")

      assert policy.(get(conn, ~p"/login")) == ["camera=(self)"]
      assert policy.(post(conn, ~p"/login", login: %{password: "nope"})) == ["camera=(self)"]
      assert policy.(post(conn, ~p"/login/code", login: %{code: "nope"})) == ["camera=(self)"]
      assert policy.(get(conn, ~p"/login/link/#{link_token()}")) == ["camera=()"]
    end

    test "leaves every other page without the camera", %{conn: conn} do
      assert conn |> get(~p"/") |> get_resp_header("permissions-policy") == ["camera=()"]
    end

    @tag :logged_out
    test "sends a code that stays out of the server's log", %{conn: conn} do
      code = "/login/link/" <> link_token()
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        ExUnit.CaptureLog.capture_log([level: :debug], fn ->
          post(conn, ~p"/login/code", login: %{code: code})
        end)

      assert log =~ "POST /login/code"
      assert log =~ "[FILTERED]"
      refute log =~ code
    end
  end
end
