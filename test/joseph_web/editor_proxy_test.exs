defmodule JosephWeb.EditorProxyTest do
  use JosephWeb.ConnCase

  import ExUnit.CaptureLog

  alias Joseph.EditorUpstream
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Workspaces.Workspace
  alias JosephWeb.EditorProxy

  # The test connection wants a type for a body, so every test's has one.
  # The logged-in `conn` is used again for each request: recycling it
  # would keep only cookies, and a test session is not one.
  setup %{conn: conn} do
    %{conn: put_req_header(conn, "content-type", "application/octet-stream")}
  end

  setup do
    path = Path.join([Paths.get(:workspaces), "ed#{System.unique_integer([:positive])}", "w"])
    File.mkdir_p!(Path.join(path, "lib"))
    on_exit(fn -> File.rm_rf(Path.dirname(path)) end)
    Repo.insert!(%Workspace{type: "repo", repo: "demo", branch: "b", path: path})

    %{socket: EditorUpstream.start(), folder: path}
  end

  defp account(conn), do: conn |> response(200) |> Jason.decode!()

  # A browser that sends fetch metadata, as every current one does.
  defp as_document(conn) do
    conn
    |> put_req_header("sec-fetch-dest", "document")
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
        |> put_req_header("origin", "http://localhost")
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
      Joseph.Auth.revoke_device(device.id)
      assert conn |> get("/vscode/static/x.js") |> response(401)
    end
  end

  describe "what is passed on" do
    test "the request goes to the editor as it came, path, query and body", %{conn: conn} do
      conn =
        conn
        |> put_req_header("origin", "http://localhost")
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
      assert account["headers"]["x-forwarded-host"] == "joseph.example"
      assert get_resp_header(conn, "x-from-editor") == ["yes"]
    end

    test "the session cookie stays here and other cookies go through", %{conn: conn} do
      conn =
        conn
        |> put_req_header("cookie", "vscode-theme=dark; _joseph_key=SECRET; other=1")
        |> get("/vscode/static/x.js")

      assert account(conn)["headers"]["cookie"] == "vscode-theme=dark; other=1"

      alone =
        build_conn() |> log_in() |> elem(0) |> put_req_header("cookie", "_joseph_key=SECRET")

      refute Map.has_key?(account(get(alone, "/vscode/static/x.js"))["headers"], "cookie")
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
      assert get_resp_header(own, "content-security-policy") == []

      for path <- [
            "/vscode/oss-dev/vscode-remote-resource?path=/x/evil.svg",
            "/vscode/vscode-remote-resource?path=/x/evil.svg",
            "/vscode/oss-dev/web-extension-resource/x/y.html",
            "/vscode/anything-else"
          ] do
        conn = conn |> get(path)
        assert response(conn, 200)
        assert get_resp_header(conn, "content-security-policy") == ["sandbox"], path
        assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      end
    end
  end

  describe "the editor being away" do
    test "with no editor configured, every address is a 404", %{conn: conn, folder: folder} do
      EditorUpstream.configure(nil)
      assert conn |> get("/vscode/?folder=" <> folder) |> response(404) =~ "not set up"
      assert conn |> get("/vscode/static/x.js") |> response(404)
      refute_received {:editor_request, _}
    end

    test "with nothing on the socket, the answer is a 502", %{conn: conn} do
      EditorUpstream.configure(Path.join(System.tmp_dir!(), "ed-nobody.sock"))

      log =
        capture_log(fn ->
          assert conn |> get("/vscode/static/x.js") |> response(502) =~ "not answering"
        end)

      assert log =~ "no answer from the editor"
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

  describe "the origin" do
    test "a request that changes something needs this app's origin", %{conn: conn} do
      log =
        capture_log(fn ->
          assert conn |> post("/vscode/x", "") |> response(403)

          assert conn
                 |> put_req_header("origin", "https://evil.example")
                 |> post("/vscode/x", "")
                 |> response(403)

          assert conn
                 |> put_req_header("origin", "null")
                 |> put("/vscode/x", "")
                 |> response(403)
        end)

      assert log =~ "another origin"
      refute_received {:editor_request, _}

      assert conn
             |> put_req_header("origin", "http://localhost")
             |> post("/vscode/x", "")
             |> response(200)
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
      end)

      refute_received {:editor_request, _}
    end
  end

  describe "the document rule" do
    test "only the editor's own pages and package files open as a page or a frame", %{
      conn: conn,
      folder: folder
    } do
      for path <- [
            "/vscode/oss-dev/vscode-remote-resource?path=" <> folder <> "/evil.svg",
            "/vscode/vscode-remote-resource?path=" <> folder <> "/evil.html",
            "/vscode/oss-dev/web-extension-resource/a/b/index.html",
            "/vscode/version",
            "/vscode/x/y/static/z.html"
          ] do
        assert conn |> as_document() |> get(path) |> response(403), path

        framed = conn |> put_req_header("sec-fetch-dest", "iframe") |> get(path)
        assert response(framed, 403), path
      end

      refute_received {:editor_request, _}

      for path <- [
            "/vscode/?folder=" <> folder,
            "/vscode/callback?code=x",
            "/vscode/oss-dev/static/out/vs/workbench/worker/webWorkerExtensionHostIframe.html",
            "/vscode/static/x.html"
          ] do
        assert conn |> as_document() |> get(path) |> response(200), path
      end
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

      assert conn
             |> get("/vscode/?folder=" <> folder <> "&payload=%5B%5D")
             |> response(200)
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
        |> put_req_header("origin", "http://localhost")
        |> post("/vscode/?folder=" <> folder, "")

      assert response(conn, 405)
      refute_received {:editor_request, _}
    end
  end

  describe "folder/1" do
    test "reads the query as the editor's page does" do
      assert EditorProxy.folder("folder=/a/b") == {:ok, "/a/b"}
      assert EditorProxy.folder("x=1&folder=%2Fa%2Fb+c&y") == {:ok, "/a/b c"}
      assert EditorProxy.folder("") == {:error, :no_folder}
      assert EditorProxy.folder("payload=[]") == {:error, :no_folder}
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
