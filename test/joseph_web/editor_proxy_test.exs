defmodule JosephWeb.EditorProxyTest do
  use JosephWeb.ConnCase

  import ExUnit.CaptureLog

  alias Joseph.EditorUpstream
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Workspaces.Workspace
  alias JosephWeb.EditorProxy

  @worker_host "/vscode/oss-dev/static/out/vs/workbench/services/extensions/worker/webWorkerExtensionHostIframe.html"

  # The test connection wants a type for a body, so every test's has one.
  # The logged-in `conn` is used again for each request: recycling it
  # would keep only cookies, and a test session is not one. Every request
  # says it comes from a page of this app, as a browser's own do, unless
  # a test says otherwise.
  setup %{conn: conn} do
    conn =
      conn
      |> put_req_header("content-type", "application/octet-stream")
      |> put_req_header("sec-fetch-site", "same-origin")

    %{conn: conn}
  end

  setup do
    path = Path.join([Paths.get(:workspaces), "ed#{System.unique_integer([:positive])}", "w"])
    File.mkdir_p!(Path.join(path, "lib"))
    on_exit(fn -> File.rm_rf(Path.dirname(path)) end)
    Repo.insert!(%Workspace{type: "repo", repo: "demo", branch: "b", path: path})

    %{socket: EditorUpstream.start(), folder: path}
  end

  defp account(conn), do: conn |> response(200) |> Jason.decode!()

  # The app's own origin, as a browser writes it.
  defp origin, do: JosephWeb.Endpoint.url()

  # A browser opening a page at the top level, from `site`.
  defp as_document(conn, site \\ "same-origin") do
    conn
    |> put_req_header("sec-fetch-site", site)
    |> put_req_header("sec-fetch-dest", "document")
    |> put_req_header("sec-fetch-mode", "navigate")
  end

  # A browser loading a frame, from `site`.
  defp as_frame(conn, site \\ "same-origin") do
    conn
    |> put_req_header("sec-fetch-site", site)
    |> put_req_header("sec-fetch-dest", "iframe")
    |> put_req_header("sec-fetch-mode", "navigate")
  end

  describe "the login" do
    @tag :logged_out
    test "nothing reaches the editor from a browser that is not logged in", %{conn: conn} do
      assert conn |> get("/vscode/static/out/main.js") |> response(401)
      assert conn |> post("/vscode/anything", "x") |> response(401)

      upgrade =
        conn
        |> put_req_header("upgrade", "websocket")
        |> put_req_header("connection", "Upgrade")
        |> put_req_header("origin", origin())
        |> get("/vscode/")

      assert response(upgrade, 401)
      assert upgrade.state == :sent

      refute_received {:editor_request, _}
    end

    @tag :logged_out
    test "a page request is sent to log in", %{conn: conn, folder: folder} do
      conn = conn |> as_document() |> get("/vscode/?folder=" <> folder)
      assert redirected_to(conn) == "/login"

      conn = build_conn() |> put_req_header("accept", "text/html") |> get("/vscode/")
      assert redirected_to(conn) == "/login"
      refute_received {:editor_request, _}
    end

    @tag :logged_out
    test "a session cookie that names no device is not a login", %{conn: conn} do
      conn =
        conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> Plug.Conn.put_session("device_token", "made-up")
        |> get("/vscode/static/out/main.js")

      assert response(conn, 401)
      refute_received {:editor_request, _}
    end

    test "a revoked device is logged out of the editor too", %{conn: conn, device: device} do
      assert conn |> get("/vscode/static/x.js") |> response(200)
      capture_log(fn -> Joseph.Auth.revoke_device(device.id) end)
      assert conn |> get("/vscode/static/x.js") |> response(401)
    end
  end

  describe "what is passed on" do
    test "the request goes to the editor as it came, path, query and body", %{conn: conn} do
      conn =
        conn
        |> put_req_header("origin", origin())
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> put_req_header("x-forwarded-host", "joseph.example")
        |> post("/vscode/oss-dev/some%20path?a=1&b=two%20words", "raw=body&as=sent")

      account = account(conn)
      assert account["method"] == "POST"
      assert account["path"] == "/vscode/oss-dev/some%20path"
      assert account["query"] == "a=1&b=two%20words"
      # The endpoint's parsers have not read it first.
      assert account["body"] == "raw=body&as=sent"
      # Sent on in chunks, with no length taken from the browser's header.
      refute Map.has_key?(account["headers"], "content-length")
      assert account["headers"]["x-other"] == nil
      assert get_resp_header(conn, "x-from-editor") == ["yes"]
    end

    # openvscode-server writes the addresses in its page from
    # `X-Forwarded-Prefix` and its own host from `X-Original-Host` or
    # `X-Forwarded-Host`, so it is told nothing a proxy in front of this
    # server says of the request.
    test "what a proxy in front said of the request does not reach the editor", %{conn: conn} do
      conn =
        conn
        |> put_req_header("x-forwarded-prefix", "//evil.example")
        |> put_req_header("x-forwarded-host", "joseph.example")
        |> put_req_header("x-original-host", "other.example")
        |> put_req_header("x-forwarded-for", "10.0.0.9")
        |> put_req_header("x-forwarded-proto", "https")
        |> put_req_header("forwarded", "for=10.0.0.9;host=evil.example")
        |> get("/vscode/static/x.js")

      headers = account(conn)["headers"]

      refute Enum.any?(Map.keys(headers), &String.starts_with?(&1, "x-forwarded-"))
      refute Map.has_key?(headers, "forwarded")
      refute Map.has_key?(headers, "x-original-host")
      # The one host the editor is told is the request's own.
      refute "other.example" in Map.values(headers)
    end

    test "the editor is shown the headers it reads and no other", %{conn: conn} do
      read = [
        {"accept-language", "en-GB"},
        {"if-none-match", ~s(W/"1-2-3")},
        {"origin", origin()},
        {"x-client-name", "VSCode"},
        {"x-machine-id", "m1"}
      ]

      kept = [{"x-requested-with", "XMLHttpRequest"}, {"x-csrf-token", "t"}, {"sec-ch-ua", "b"}]

      conn =
        Enum.reduce(read ++ kept, conn, fn {name, value}, conn ->
          put_req_header(conn, name, value)
        end)

      headers = account(get(conn, "/vscode/static/x.js"))["headers"]

      for {name, value} <- read, do: assert(headers[name] == value)
      for {name, _value} <- kept, do: refute(Map.has_key?(headers, name))
      refute Map.has_key?(headers, "sec-fetch-site")
    end

    test "a body is passed on up to the limit and not a byte further", %{
      conn: conn,
      socket: socket
    } do
      EditorUpstream.configure(socket, max_body: 2_500_000)
      conn = put_req_header(conn, "origin", origin())

      # As much as the limit allows arrives whole, in more than one piece.
      whole = :binary.copy("a", 2_500_000)
      assert account(post(conn, "/vscode/oss-dev/save", whole))["body"] == whole
      assert_received {:editor_request, %{"path" => "/vscode/oss-dev/save"}}

      # One byte more is refused, whether it is in the last piece of
      # several or the body is a single piece.
      for limit <- [2_500_000, 10] do
        EditorUpstream.configure(socket, max_body: limit)

        log =
          capture_log(fn ->
            answer = post(conn, "/vscode/oss-dev/save", :binary.copy("a", limit + 1))
            assert response(answer, 413) =~ "more than the editor takes"
          end)

        refute log =~ "aaaa"
        refute_received {:editor_request, _}
      end
    end

    # A cookie whose name only begins like the editor's can be another
    # program's, set for the whole host.
    test "only the cookie the editor reads goes through, by its whole name", %{conn: conn} do
      conn =
        conn
        |> put_req_header(
          "cookie",
          "vscode-tkn=t; _joseph_key=SECRET; other=1; vscode.nls.locale=de; xvscode-a=1; " <>
            "vscode=2; vscode-session=elsewhere; vscode.nls.locale.more=3; VSCODE.NLS.LOCALE=4"
        )
        |> get("/vscode/static/x.js")

      assert account(conn)["headers"]["cookie"] == "vscode.nls.locale=de"

      alone =
        build_conn()
        |> log_in()
        |> elem(0)
        |> put_req_header("sec-fetch-site", "same-origin")
        |> put_req_header("cookie", "_joseph_key=SECRET")

      refute Map.has_key?(account(get(alone, "/vscode/static/x.js"))["headers"], "cookie")
    end

    test "a credential and the page the browser came from are not shown to the editor", %{
      conn: conn
    } do
      conn =
        conn
        |> put_req_header("authorization", "Basic dXNlcjpwYXNz")
        |> put_req_header("referer", origin() <> "/history?q=private+words")
        |> get("/vscode/static/x.js")

      headers = account(conn)["headers"]
      refute Map.has_key?(headers, "authorization")
      refute Map.has_key?(headers, "referer")
    end

    test "the editor cannot set the session cookie", %{conn: conn} do
      conn = get(conn, "/vscode/set-cookie")
      assert response(conn, 200) == "cookies"
      cookies = get_resp_header(conn, "set-cookie")
      assert "vscode-theme=dark; path=/vscode" in cookies
      refute Enum.any?(cookies, &(&1 =~ "stolen"))
    end

    test "headers of the connection itself are not passed either way", %{conn: conn} do
      conn =
        conn
        |> put_req_header("connection", "keep-alive, x-secret-hop")
        |> put_req_header("x-secret-hop", "1")
        |> put_req_header("te", "trailers")
        |> get("/vscode/static/x.js")

      headers = account(conn)["headers"]
      refute Map.has_key?(headers, "x-secret-hop")
      refute Map.has_key?(headers, "te")
      assert get_resp_header(conn, "connection") == []
      # The stand-in's `Connection` names this header of its answer.
      assert get_resp_header(conn, "x-editor-hop") == []
      assert get_resp_header(conn, "x-from-editor") == ["yes"]
    end

    test "a long answer comes through whole", %{conn: conn} do
      body = conn |> get("/vscode/big") |> response(200)
      assert byte_size(body) == 64 * 65_536
    end

    test "an answer with no body is passed as one", %{conn: conn} do
      assert conn |> get("/vscode/no-content") |> response(204) == ""
    end

    test "an answer cut short drops the connection, so it is not taken as whole", %{conn: conn} do
      capture_log(fn ->
        assert_raise JosephWeb.EditorProxy.Error, fn -> get(conn, "/vscode/cut") end
      end)
    end

    test "every answer is marked so that it cannot pass for a page of the app", %{conn: conn} do
      own = get(conn, "/vscode/oss-dev/static/out/workbench.js")
      assert get_resp_header(own, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(own, "x-frame-options") == ["SAMEORIGIN"]
      assert get_resp_header(own, "cross-origin-resource-policy") == ["same-origin"]
      assert get_resp_header(own, "referrer-policy") == ["no-referrer"]
      # A script of the package is not a page, and a worker made from it
      # keeps its origin.
      assert get_resp_header(own, "content-security-policy") == []

      for path <- [
            "/vscode/oss-dev/vscode-remote-resource?path=/x/evil.svg",
            "/vscode/vscode-remote-resource?path=/x/evil.svg",
            "/vscode/oss-dev/web-extension-resource/x/y.html",
            "/vscode/anything-else",
            "/vscode/callback?vscode-reqid=1",
            # HTML and SVG in the editor's own package, fetched by a script.
            "/vscode/oss-dev/static/out/vs/workbench/contrib/webview/browser/pre/index.html",
            "/vscode/static/extensions/github-authentication/media/index.html",
            "/vscode/oss-dev/static/extensions/theme/icon.svg",
            @worker_host
          ] do
        conn = conn |> get(path)
        assert response(conn, 200)
        assert get_resp_header(conn, "content-security-policy") == ["sandbox"], path
        assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      end
    end

    # nginx takes an answer whole unless it is told not to, and would go
    # on handing it to the browser after a logout had cut it off here.
    test "every answer asks a proxy in front to pass it on as it comes", %{
      conn: conn,
      folder: folder
    } do
      package = get(conn, "/vscode/oss-dev/static/out/workbench.js")

      for conn <- [
            package,
            get(conn, "/vscode/oss-dev/vscode-remote-resource?path=/x/notes.js"),
            conn |> as_document() |> get("/vscode/?folder=" <> folder)
          ] do
        assert response(conn, 200)
        assert get_resp_header(conn, "x-accel-buffering") == ["no"]
      end

      headers = [{"X-Accel-Buffering", "yes"}, {"content-type", "text/javascript"}]
      answer = JosephWeb.EditorProxy.Upstream.response_headers(headers, package, "_joseph_key")
      assert for({"x-accel-buffering", value} <- answer, do: value) == ["no"]
    end

    test "no page of the editor may use the camera, whatever the editor says of it", %{
      conn: conn,
      folder: folder
    } do
      page = conn |> as_document() |> get("/vscode/?folder=" <> folder)
      assert response(page, 200)
      assert get_resp_header(page, "permissions-policy") == ["camera=()"]

      worker = conn |> as_frame() |> get(@worker_host)
      assert response(worker, 200)
      assert get_resp_header(worker, "permissions-policy") == ["camera=()"]

      headers = [{"Permissions-Policy", "camera=*"}, {"content-type", "text/html"}]
      answer = JosephWeb.EditorProxy.Upstream.response_headers(headers, page, "_joseph_key")
      assert for({"permissions-policy", value} <- answer, do: value) == ["camera=()"]
    end

    test "nothing is kept by a cache shared with anyone else", %{conn: conn} do
      # The editor says its package files may be cached by anyone.
      package = get(conn, "/vscode/oss-dev/static/out/workbench.js")
      assert get_resp_header(package, "cache-control") == ["private, max-age=3600"]

      for path <- [
            "/vscode/oss-dev/vscode-remote-resource?path=/x/notes.js",
            "/vscode/static-looking/static.js",
            "/vscode/anything-else"
          ] do
        assert conn |> get(path) |> get_resp_header("cache-control") == ["private, no-store"],
               path
      end
    end

    # The editor serves its package under `static` and under its own
    # `<quality>-<commit>/static`, and answers 404 under any other first
    # part. Such a path was once taken for the package's all the same.
    test "only the editor's own version prefix names its package", %{conn: conn} do
      commit = String.duplicate("0123456789abcdef", 3) |> binary_part(0, 40)

      for version <- ["oss-dev", "stable-" <> commit, "insider-" <> commit] do
        assert EditorProxy.static?([version, "static", "out", "main.js"]), version
      end

      assert EditorProxy.static?(["static", "out", "main.js"])

      for version <- [
            "x",
            "oss-dev2",
            "stable-abc",
            "Stable-" <> commit,
            "stable-" <> commit <> "0",
            "-dev",
            "oss-",
            "a-b-dev",
            "vscode-remote-resource"
          ] do
        refute EditorProxy.static?([version, "static", "out", "main.js"]), version

        refute EditorProxy.worker_host?(
                 [version, "static"] ++
                   ~w(out vs workbench services extensions worker webWorkerExtensionHostIframe.html)
               ),
               version
      end

      answer = get(conn, "/vscode/anything/static/out/main.js")
      assert response(answer, 200)
      assert get_resp_header(answer, "cache-control") == ["private, no-store"]
      assert get_resp_header(answer, "content-security-policy") == ["sandbox"]

      own = get(conn, "/vscode/oss-dev/static/out/main.js")
      assert get_resp_header(own, "cache-control") == ["private, max-age=3600"]
      assert get_resp_header(own, "content-security-policy") == []
    end

    test "the editor's page is not kept at all", %{conn: conn, folder: folder} do
      conn = conn |> as_document() |> get("/vscode/?folder=" <> folder)
      assert response(conn, 200)
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      assert get_resp_header(conn, "content-security-policy") == []
    end
  end

  describe "the editor being away" do
    test "with no editor configured, every address is a 404", %{conn: conn, folder: folder} do
      EditorUpstream.configure(nil)
      assert conn |> get("/vscode/?folder=" <> folder) |> response(404) =~ "not set up"
      assert conn |> get("/vscode/static/x.js") |> response(404)
      refute_received {:editor_request, _}
    end

    test "with nothing on the socket, the answer is a 502", %{conn: conn, folder: folder} do
      EditorUpstream.configure(Path.join(System.tmp_dir!(), "ed-nobody.sock"))

      log =
        capture_log(fn ->
          assert conn |> get("/vscode/static/x.js") |> response(502) =~ "not answering"

          # A browser opening the editor is told so on a page, which the
          # Android app shows in place of its own "cannot be reached".
          page = conn |> as_document() |> get("/vscode/?folder=" <> folder)
          assert html_response(page, 502) =~ "The editor is not answering"
          assert get_resp_header(page, "refresh") == []
          assert get_resp_header(page, "x-joseph-editor") == ["not-answering"]
          assert get_resp_header(page, "permissions-policy") == ["camera=()"]
        end)

      assert log =~ "no answer from the editor"
    end
  end

  describe "a logout" do
    test "shuts the editor for every device until it has restarted", %{
      conn: conn,
      socket: socket,
      folder: folder
    } do
      file = Path.join(System.tmp_dir!(), "ed-restart-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(file) end)
      EditorUpstream.configure(socket, restart_file: file, restart_poll: 10)

      {_other, gone} = log_in(build_conn())
      assert conn |> get("/vscode/static/x.js") |> response(200)
      assert_received {:editor_request, _}

      capture_log(fn -> Joseph.Auth.revoke_device(gone.id) end)

      # The restart was asked for, and until it happens nobody gets in:
      # the terminal the other device left is still running in there.
      assert File.exists?(file)
      refused = get(conn, "/vscode/static/x.js")
      assert response(refused, 503) =~ "restarting"
      assert get_resp_header(refused, "retry-after") == ["2"]
      assert get_resp_header(refused, "refresh") == []

      # A browser opening the editor gets a page that says so and asks
      # again by itself.
      page = conn |> as_document() |> get("/vscode/?folder=" <> folder)
      assert html_response(page, 503) =~ "The editor is restarting"
      assert get_resp_header(page, "refresh") == ["3"]
      assert get_resp_header(page, "retry-after") == ["2"]
      # By which the Android app knows the server itself answered.
      assert get_resp_header(page, "x-joseph-editor") == ["restarting"]
      assert get_resp_header(page, "cache-control") == ["private, no-store"]

      # That page is for a request that would have been passed. One from
      # another site is refused as it always is, so that it is never
      # answered with a page of this origin that then asks for the editor
      # itself.
      capture_log(fn ->
        elsewhere = conn |> as_document("cross-site") |> get("/vscode/?folder=" <> folder)
        assert html_response(elsewhere, 403) =~ "not from a link on another site"
        assert get_resp_header(elsewhere, "refresh") == []

        assert conn
               |> put_req_header("sec-fetch-site", "cross-site")
               |> get("/vscode/static/x.js")
               |> response(403)
      end)

      upgrade =
        conn
        |> put_req_header("upgrade", "websocket")
        |> put_req_header("origin", origin())
        |> get("/vscode/oss-dev")

      assert response(upgrade, 503)

      Process.sleep(50)
      assert conn |> get("/vscode/static/x.js") |> response(503)
      refute_received {:editor_request, _}

      capture_log(fn ->
        EditorUpstream.restart(socket)
        wait_until(fn -> not Joseph.Editor.Guard.held?() end)
      end)

      assert conn |> get("/vscode/static/x.js") |> response(200)
    end
  end

  defp wait_until(check, tries \\ 200) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("the condition never held")
      true -> Process.sleep(10) && wait_until(check, tries - 1)
    end
  end

  # A request that passed the login and the hold just before a device was
  # logged out went on being passed, both ways, for as long as it took.
  describe "a logout while a request is being passed on" do
    test "before any of the answer: nothing of it is passed back", %{conn: conn} do
      capture_log(fn ->
        refused = get(conn, "/vscode/held-first")
        assert response(refused, 503) =~ "restarting"
        assert get_resp_header(refused, "retry-after") == ["2"]
        refute refused.resp_body =~ "asked for"
      end)

      assert Joseph.Editor.Guard.held?()
    end

    test "part way through the answer: the rest is dropped with the connection", %{conn: conn} do
      capture_log(fn ->
        error =
          assert_raise JosephWeb.EditorProxy.Error, fn -> get(conn, "/vscode/held-midway") end

        assert error.message =~ ":held"
      end)

      assert Joseph.Editor.Guard.held?()
    end

    test "before the request is sent: it never reaches the editor", %{conn: conn, socket: socket} do
      capture_log(fn -> assert Joseph.Editor.Guard.restart() == :asked end)

      # As for a request the proxy's own checks let through a moment ago.
      for method <- ["GET", "POST"] do
        conn =
          %{
            conn
            | method: method,
              request_path: "/vscode/static/x.js",
              path_info: ~w(vscode static x.js)
          }
          |> JosephWeb.EditorProxy.Upstream.forward(socket, "_joseph_key")

        assert response(conn, 503) =~ "restarting"
      end

      refute_received {:editor_request, _}
    end
  end

  describe "a device logged out, with the editor left open, while its request is passed on" do
    test "before any of the answer: nothing of it is passed back", %{conn: conn} do
      refused = get(conn, "/vscode/logged-out-first")
      assert response(refused, 401) =~ "Log in"
      refute Joseph.Editor.Guard.held?()
    end

    test "part way through the answer: the rest is dropped with the connection", %{conn: conn} do
      capture_log(fn ->
        error =
          assert_raise EditorProxy.Error, fn -> get(conn, "/vscode/logged-out-midway") end

        assert error.message =~ ":logged_out"
      end)
    end

    test "before the request is sent: it never reaches the editor", %{
      conn: conn,
      device: device,
      socket: socket
    } do
      Repo.update_all(Joseph.Auth.Device, set: [revoked_at: DateTime.utc_now()])

      for method <- ["GET", "POST"] do
        conn =
          %{conn | method: method, request_path: "/vscode/x", path_info: ~w(vscode x)}
          |> Plug.Conn.assign(:current_device, device)
          |> EditorProxy.Upstream.forward(socket, "_joseph_key")

        assert response(conn, 401)
      end

      refute_received {:editor_request, _}
    end
  end

  describe "paths" do
    test "a path that is not written plainly never reaches the editor", %{conn: conn} do
      for path <- [
            "/vscode/../etc/passwd",
            "/vscode/static/../../x",
            "/vscode/./x",
            "/vscode/a%2f..%2fb",
            "/vscode/a%2Fb",
            "/vscode/%2e%2e/x",
            "/vscode/a%5cb",
            "/vscode/a%00b",
            "/vscode/%zz",
            "/vscode//x",
            "/vscode/x//"
          ] do
        assert conn |> get(path) |> response(400), path
      end

      refute_received {:editor_request, _}
    end

    test "other addresses of the app are not the proxy's", %{conn: conn} do
      assert conn |> get("/vscodex") |> response(404)
      refute_received {:editor_request, _}
    end
  end

  describe "where a request comes from" do
    test "a file is passed only to a request a page of this app started", %{conn: conn} do
      capture_log(fn ->
        for site <- ["cross-site", "same-site", "none", "SAME-ORIGIN", ""] do
          refused = conn |> put_req_header("sec-fetch-site", site) |> get("/vscode/static/x.js")
          assert response(refused, 403) =~ "did not come from this app", site
        end

        # A client that does not say is not taken on trust.
        assert conn
               |> delete_req_header("sec-fetch-site")
               |> get("/vscode/static/x.js")
               |> response(403)

        # Nor one that says it twice, whatever it says.
        for said <- [
              ["same-origin", "same-origin"],
              ["same-origin", "cross-site"],
              ["same-origin, same-origin"]
            ] do
          twice = %{
            conn
            | req_headers:
                Enum.reject(conn.req_headers, &(elem(&1, 0) == "sec-fetch-site")) ++
                  Enum.map(said, &{"sec-fetch-site", &1})
          }

          assert twice |> get("/vscode/static/x.js") |> response(403), inspect(said)

          upgrade =
            twice
            |> put_req_header("upgrade", "websocket")
            |> put_req_header("origin", origin())
            |> get("/vscode/oss-dev")

          assert response(upgrade, 403), inspect(said)
        end

        assert conn
               |> put_req_header("sec-fetch-site", "cross-site")
               |> get("/vscode/vscode-remote-resource?path=/etc/hostname")
               |> response(403)
      end)

      refute_received {:editor_request, _}

      assert conn |> get("/vscode/static/x.js") |> response(200)
    end

    test "the editor's page opens from this app, or from no page at all", %{
      conn: conn,
      folder: folder
    } do
      for site <- ["same-origin", "none"] do
        assert conn |> as_document(site) |> get("/vscode/?folder=" <> folder) |> response(200)
      end
    end

    test "the editor's page does not open for another site, in a frame, or unasked", %{
      conn: conn,
      folder: folder
    } do
      log =
        capture_log(fn ->
          for site <- ["cross-site", "same-site"] do
            refused = conn |> as_document(site) |> get("/vscode/?folder=" <> folder)
            assert html_response(refused, 403) =~ "editor-refused-message", site
          end

          for site <- ["same-origin", "cross-site"] do
            refused = conn |> as_frame(site) |> get("/vscode/?folder=" <> folder)
            assert html_response(refused, 403) =~ "only from Joseph itself", site
          end

          # A navigation that does not say where it began.
          unsaid =
            conn
            |> delete_req_header("sec-fetch-site")
            |> put_req_header("sec-fetch-mode", "navigate")
            |> put_req_header("sec-fetch-dest", "document")
            |> get("/vscode/?folder=" <> folder)

          assert response(unsaid, 403)
        end)

      assert log =~ "from elsewhere"
      refute_received {:editor_request, _}
    end

    # A service worker that answered fetches for the whole app would make
    # the requests itself, and a browser may then call them `same-origin`
    # whoever began them. The app's worker handles pushes only; this fails
    # if it ever takes fetches, so that the editor's rule is looked at too.
    test "the app's service worker does not stand between a browser and the editor" do
      worker = File.read!(Application.app_dir(:joseph, "priv/static/sw.js"))
      refute worker =~ ~r/addEventListener\(\s*["']fetch/
      refute worker =~ "onfetch"
    end

    test "only the editor's page may be asked for from no page", %{conn: conn} do
      capture_log(fn ->
        for path <- ["/vscode/callback?vscode-reqid=1", @worker_host, "/vscode/static/x.js"] do
          assert conn |> as_document("none") |> get(path) |> response(403), path
        end
      end)

      refute_received {:editor_request, _}
    end
  end

  describe "the origin" do
    test "a request that changes something needs this app's origin", %{conn: conn} do
      %URI{port: port} = JosephWeb.Endpoint.struct_url()

      log =
        capture_log(fn ->
          assert conn |> post("/vscode/x", "") |> response(403)

          for other <- [
                "https://evil.example",
                "null",
                # The same host is not the same origin.
                "https://localhost:#{port}",
                "http://localhost:#{port + 1}",
                "http://localhost",
                "http://localhost.evil.example:#{port}",
                "http://user@localhost:#{port}",
                origin() <> "/",
                origin() <> "?x"
              ] do
            assert conn
                   |> put_req_header("origin", other)
                   |> post("/vscode/x", "")
                   |> response(403),
                   other
          end

          assert conn |> put_req_header("origin", "null") |> put("/vscode/x", "") |> response(403)
        end)

      assert log =~ "another origin"
      refute_received {:editor_request, _}

      assert conn |> put_req_header("origin", origin()) |> post("/vscode/x", "") |> response(200)
    end

    test "a websocket needs this app's origin before it is taken", %{conn: conn} do
      upgrade = fn conn, headers ->
        conn = conn |> put_req_header("upgrade", "websocket")

        Enum.reduce(headers, conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
      end

      capture_log(fn ->
        assert conn |> upgrade.([]) |> get("/vscode/oss-dev") |> response(403)

        assert conn
               |> upgrade.([{"origin", "https://evil.example"}])
               |> get("/vscode/oss-dev")
               |> response(403)

        # A websocket is a GET, whatever else claims to be one.
        assert conn
               |> upgrade.([{"origin", "https://evil.example"}])
               |> post("/vscode/oss-dev", "")
               |> response(403)

        # The right origin, and a browser that says another site began it.
        assert conn
               |> upgrade.([{"origin", origin()}, {"sec-fetch-site", "cross-site"}])
               |> get("/vscode/oss-dev")
               |> response(403)
      end)

      refute_received {:editor_request, _}
    end

    test "the origins are the app's address and those listed, each exactly" do
      %URI{scheme: scheme, port: port} = JosephWeb.Endpoint.struct_url()
      own = {scheme, "localhost", port}

      # In development the endpoint checks no origin. The editor still does.
      assert EditorProxy.origins(false) == [own]
      assert EditorProxy.origins(true) == [own]
      assert EditorProxy.origins(:conn) == [own]

      assert EditorProxy.origins([
               "//localhost",
               "//10.0.0.5",
               "//Joseph.Example:8443",
               "https://other.example",
               "http://plain.example:8080",
               "//*.wild.example",
               "ftp://files.example",
               "nonsense"
             ]) == [
               own,
               {scheme, "10.0.0.5", port},
               {scheme, "joseph.example", 8443},
               {"https", "other.example", 443},
               {"http", "plain.example", 8080}
             ]

      assert EditorProxy.origin?(JosephWeb.Endpoint.url())
      refute EditorProxy.origin?("https://evil.example")
      refute EditorProxy.origin?("null")
      refute EditorProxy.origin?("")
    end
  end

  describe "the document rule" do
    test "a file of a workspace or of the package never opens as a page or a frame", %{
      conn: conn,
      folder: folder
    } do
      for path <- [
            "/vscode/oss-dev/vscode-remote-resource?path=" <> folder <> "/evil.svg",
            "/vscode/vscode-remote-resource?path=" <> folder <> "/evil.html",
            "/vscode/oss-dev/web-extension-resource/a/b/index.html",
            "/vscode/version",
            "/vscode/x/y/static/z.html",
            # The editor's own package: every HTML file in it but one.
            "/vscode/static/x.html",
            "/vscode/oss-dev/static/out/vs/code/browser/workbench/workbench.html",
            "/vscode/oss-dev/static/out/vs/code/browser/workbench/callback.html",
            "/vscode/oss-dev/static/out/vs/workbench/contrib/webview/browser/pre/index.html",
            "/vscode/oss-dev/static/out/vs/workbench/contrib/webview/browser/pre/fake.html",
            "/vscode/oss-dev/static/extensions/github-authentication/media/index.html",
            "/vscode/oss-dev/static/extensions/microsoft-authentication/media/index.html",
            "/vscode/oss-dev/static/out/main.js",
            # Where a sign-in at another site would send the browser back.
            "/vscode/callback?vscode-reqid=1&vscode-scheme=vscode&vscode-authority=x.y"
          ] do
        assert conn |> as_document() |> get(path) |> response(403), path
        assert conn |> as_frame() |> get(path) |> response(403), path

        for dest <- ["embed", "object", "frame", "fencedframe"] do
          assert conn |> put_req_header("sec-fetch-dest", dest) |> get(path) |> response(403),
                 path
        end
      end

      refute_received {:editor_request, _}
    end

    # Finding 1 of the review of PR 181: the page that hosts the editor's
    # extension worker takes `parentOrigin` from its address and runs the
    # script a message from that origin names. Opened from another site in
    # a pop-up, it ran that site's script as the logged-in user.
    test "the worker's page does not open as a page, whoever asks", %{conn: conn} do
      attack = @worker_host <> "?parentOrigin=" <> URI.encode_www_form("http://evil.example")

      capture_log(fn ->
        for path <- [attack, @worker_host], site <- ["cross-site", "same-site", "none"] do
          assert conn |> as_document(site) |> get(path) |> response(403), inspect({path, site})
          assert conn |> as_frame(site) |> get(path) |> response(403), inspect({path, site})
        end

        # From this app too: a link in a message is a page of this app.
        assert conn |> as_document() |> get(attack) |> response(403)
        assert conn |> as_document() |> get(@worker_host) |> response(403)
      end)

      refute_received {:editor_request, _}
    end

    test "the worker's page opens as a frame of this app, with no origin to trust but its own",
         %{conn: conn} do
      for query <- [
            "",
            "?&vscodeWebWorkerExtHostId=0f6a2c3e-1b1b-4c4c-9d9d-aaaaaaaaaaaa",
            "?debugged=1&vscode-coi=3&vscodeWebWorkerExtHostId=x"
          ] do
        framed = conn |> as_frame() |> get(@worker_host <> query)
        assert response(framed, 200), query
        # It must keep this origin to do its work.
        assert get_resp_header(framed, "content-security-policy") == []
        assert get_resp_header(framed, "x-frame-options") == ["SAMEORIGIN"]
        assert get_resp_header(framed, "cache-control") == ["private, no-store"]
      end

      # The same file under the path the editor uses with no version.
      plain = String.replace(@worker_host, "/oss-dev", "")
      assert conn |> as_frame() |> get(plain) |> response(200)

      for query <- [
            "?parentOrigin=" <> URI.encode_www_form("http://evil.example"),
            "?parentOrigin=" <> URI.encode_www_form(origin()),
            "?salt=x",
            "?vscodeWebWorkerExtHostId=x&parent%4Frigin=http%3A%2F%2Fevil.example",
            "?vscodeWebWorkerExtHostId=x&other=1",
            "?vscode-coi=9",
            "?%zz"
          ] do
        assert conn |> as_frame() |> get(@worker_host <> query) |> response(403), query
      end

      assert conn
             |> as_frame()
             |> put_req_header("origin", origin())
             |> post(@worker_host, "")
             |> response(403)
    end

    test "a script or a fetch may read a workspace's file", %{conn: conn, folder: folder} do
      conn =
        conn
        |> put_req_header("sec-fetch-dest", "empty")
        |> put_req_header("sec-fetch-mode", "cors")
        |> get("/vscode/oss-dev/vscode-remote-resource?path=" <> folder <> "/logo.svg")

      assert response(conn, 200)
      assert get_resp_header(conn, "content-security-policy") == ["sandbox"]
    end
  end

  describe "the folder rule" do
    test "the page opens for a workspace and a folder inside one", %{conn: conn, folder: folder} do
      assert account(get(conn, "/vscode/?folder=" <> folder))["query"] == "folder=" <> folder

      inner = URI.encode_www_form(folder <> "/lib")
      assert conn |> get("/vscode/?folder=" <> inner) |> response(200)

      for coi <- ["1", "2", "3"] do
        assert conn |> get("/vscode/?folder=" <> folder <> "&vscode-coi=" <> coi) |> response(200)
      end
    end

    # Finding 2 of the review of PR 181: `payload` went through unread, and
    # one naming `extensionDevelopmentPath` loaded and ran an extension
    # from any folder as the server's user, with no question asked.
    test "a payload is refused, with every parameter the page is not known to need", %{
      conn: conn,
      folder: folder
    } do
      payload =
        Jason.encode!([["extensionDevelopmentPath", "vscode-remote://localhost" <> folder]])

      capture_log(fn ->
        for more <- [
              "&payload=" <> URI.encode_www_form(payload),
              "&payload=%5B%5D",
              "&payload",
              "&pay%6Coad=%5B%5D",
              "&tkn=abc",
              "&locale=fr",
              "&x=1",
              "&=1",
              "&vscode-coi=9",
              "&vscode-coi=3&payload=%5B%5D"
            ] do
          for site <- ["same-origin", "none"] do
            refused = conn |> as_document(site) |> get("/vscode/?folder=" <> folder <> more)
            assert html_response(refused, 403) =~ "by its folder alone", more
          end

          # And first in the address.
          first = "/vscode/?" <> String.trim_leading(more, "&") <> "&folder=" <> folder
          assert conn |> as_document() |> get(first) |> response(403), more
        end

        # The reproduction: a page of another site sets the address.
        assert conn
               |> as_document("cross-site")
               |> get("/vscode/?folder=" <> folder <> "&payload=" <> URI.encode_www_form(payload))
               |> response(403)
      end)

      refute_received {:editor_request, _}
    end

    test "the page does not open without exactly one allowed folder", %{
      conn: conn,
      folder: folder
    } do
      capture_log(fn ->
        for query <- [
              "",
              "?ew=true",
              "?folder=",
              "?folder=/etc",
              "?folder=" <> Path.dirname(folder),
              "?folder=" <> folder <> "/lib/../../..",
              "?folder=" <> folder <> "/",
              "?folder=" <> folder <> "&folder=/etc",
              "?folder=/etc&folder=" <> folder,
              "?folder=" <> folder <> "&ew=true",
              "?folder=" <> folder <> "&workspace=/x/y.code-workspace",
              "?workspace=" <> folder <> "/a.code-workspace",
              "?folder=" <> folder <> "&%66older=/etc",
              "?folder=" <> folder <> "&fold%65r=/etc",
              "?folder=vscode-remote://localhost" <> folder,
              "?folder=file://" <> folder,
              "?folder=" <> folder <> "%00",
              "?folder=%zz",
              "?FOLDER=" <> folder
            ] do
          conn = conn |> as_document() |> get("/vscode/" <> query)
          assert html_response(conn, 403) =~ "editor-refused-message", query
        end
      end)

      refute_received {:editor_request, _}
    end

    test "a refusal is logged without the folder that was asked for", %{conn: conn} do
      log = capture_log(fn -> get(conn, "/vscode/?folder=/home/someone/private") end)
      assert log =~ "refused a folder (unknown)"
      refute log =~ "private"
    end

    test "the page's address ends in a slash, and is only ever read", %{
      conn: conn,
      folder: folder
    } do
      bare = get(conn, "/vscode?folder=" <> folder)
      assert redirected_to(bare) == "/vscode/?folder=" <> folder

      conn =
        conn
        |> put_req_header("origin", origin())
        |> post("/vscode/?folder=" <> folder, "")

      assert response(conn, 405)
      refute_received {:editor_request, _}
    end
  end

  describe "folder/1" do
    test "reads the query as the editor's page does" do
      assert EditorProxy.folder("folder=/a/b") == {:ok, "/a/b"}
      assert EditorProxy.folder("vscode-coi=3&folder=%2Fa%2Fb+c&vscode-coi") == {:ok, "/a/b c"}
      assert EditorProxy.folder("") == {:error, :no_folder}
      assert EditorProxy.folder("vscode-coi=1") == {:error, :no_folder}
      assert EditorProxy.folder("payload=[]") == {:error, :other_parameter}
      assert EditorProxy.folder("folder=/a&payload=[]") == {:error, :other_parameter}
      assert EditorProxy.folder("x=1&folder=/a&y") == {:error, :other_parameter}
      assert EditorProxy.folder("folder=/a&vscode-coi=4") == {:error, :other_parameter}
      assert EditorProxy.folder("folder=/a&folder=/a") == {:error, :several_folders}
      assert EditorProxy.folder("folder=/a&ew") == {:error, :other_window}
      assert EditorProxy.folder("workspace=/a") == {:error, :other_window}
      assert EditorProxy.folder("folder=a/b") == {:error, :invalid_path}
      assert EditorProxy.folder("folder=%") == {:error, :invalid_path}
      # A semicolon does not separate parameters there, so it does not here.
      assert EditorProxy.folder("folder=/a;folder=/b") == {:ok, "/a;folder=/b"}
    end
  end
end
