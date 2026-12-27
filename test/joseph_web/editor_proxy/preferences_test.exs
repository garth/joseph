defmodule JosephWeb.EditorProxy.PreferencesTest do
  use JosephWeb.ConnCase

  import ExUnit.CaptureLog

  alias Joseph.Editor.Preferences
  alias Joseph.EditorUpstream
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Workspaces.Workspace

  @moduletag :tmp_dir
  @path "/vscode/joseph-preferences"
  @start ~s(<script type="module" src="/vscode/oss-dev/static/out/vs/code/browser/workbench/workbench.js"></script>)

  setup %{conn: conn, tmp_dir: tmp} do
    EditorUpstream.start()
    socket = Joseph.Editor.socket()
    EditorUpstream.configure(socket, preferences_dir: Path.join(tmp, "p"))

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("sec-fetch-site", "same-origin")

    %{conn: conn, socket: socket}
  end

  defp from_here(conn), do: put_req_header(conn, "origin", JosephWeb.Endpoint.url())
  defp save(conn, method, body), do: dispatch(conn, @endpoint, method, @path, Jason.encode!(body))

  test "a browser saves a preference and another gets it", %{conn: conn} do
    body = %{name: "settings.json", text: "{}", base: nil}
    assert %{"rev" => rev} = conn |> from_here() |> save(:put, body) |> json_response(200)

    answer = get(conn, @path)

    assert json_response(answer, 200) == %{
             "files" => %{"settings.json" => %{"text" => "{}", "rev" => rev}}
           }

    assert get_resp_header(answer, "cache-control") == ["private, no-store"]
    assert get_resp_header(answer, "content-security-policy") == ["sandbox"]
    assert get_resp_header(answer, "x-content-type-options") == ["nosniff"]

    assert conn |> from_here() |> save(:put, body) |> json_response(409)
    assert conn |> from_here() |> save(:post, body) |> json_response(200)
    refute_received {:editor_request, _}
  end

  test "it is refused what the rest of the editor is", %{conn: conn, device: device} do
    body = %{name: "settings.json", text: "{}", base: nil}

    capture_log(fn ->
      assert conn |> save(:put, body) |> response(403)

      assert conn
             |> put_req_header("origin", "https://evil.example")
             |> save(:put, body)
             |> response(403)

      for site <- ["cross-site", "same-site", "none"] do
        assert conn |> put_req_header("sec-fetch-site", site) |> get(@path) |> response(403)
      end

      page =
        conn
        |> put_req_header("sec-fetch-dest", "document")
        |> put_req_header("sec-fetch-mode", "navigate")

      assert page |> get(@path) |> response(403)

      assert build_conn()
             |> put_req_header("sec-fetch-site", "same-origin")
             |> get(@path)
             |> response(401)

      Joseph.Auth.revoke_device(device.id)
      assert conn |> get(@path) |> response(401)
    end)

    assert Preferences.all() == {:ok, %{}}
    refute_received {:editor_request, _}
  end

  test "it is shut while the editor is", %{conn: conn} do
    capture_log(fn -> Joseph.Editor.Guard.restart() end)
    assert conn |> get(@path) |> response(503)
  end

  test "what is not a preference is refused", %{conn: conn} do
    conn = from_here(conn)
    assert conn |> save(:put, %{name: "../x.json", text: "{}", base: nil}) |> json_response(422)
    assert conn |> save(:put, %{name: "settings.json"}) |> json_response(400)
    assert conn |> put(@path, "{") |> json_response(400)
    assert conn |> put(@path, String.duplicate("a", 5_000_000)) |> json_response(413)
    assert conn |> delete(@path) |> json_response(405)
  end

  test "a folder that cannot be read is an error and not an empty answer", %{
    conn: conn,
    tmp_dir: tmp
  } do
    File.mkdir_p!(Path.join(tmp, "p/settings.json"))
    log = capture_log(fn -> assert conn |> get(@path) |> json_response(500) end)
    assert log =~ "the preferences cannot be kept"
  end

  describe "the editor's page" do
    setup do
      path = Path.join([Paths.get(:workspaces), "ed#{System.unique_integer([:positive])}"])
      File.mkdir_p!(path)
      on_exit(fn -> File.rm_rf(path) end)
      Repo.insert!(%Workspace{type: "repo", repo: "demo", branch: "b", path: path})
      %{folder: path}
    end

    defp open(conn, folder) do
      conn
      |> put_req_header("sec-fetch-dest", "document")
      |> put_req_header("sec-fetch-mode", "navigate")
      |> put_req_header("accept-encoding", "gzip")
      |> get("/vscode/?folder=" <> folder)
    end

    test "starts through the script", %{conn: conn, folder: folder} do
      EditorUpstream.page("<html>" <> @start <> "</html>")
      conn = open(conn, folder)
      page = html_response(conn, 200)
      [script] = page |> LazyHTML.from_document() |> LazyHTML.query("script") |> Enum.to_list()
      assert ["/assets/js/editor_page.js" <> _] = LazyHTML.attribute(script, "src")

      assert LazyHTML.attribute(script, "data-workbench") ==
               ["/vscode/oss-dev/static/out/vs/code/browser/workbench/workbench.js"]

      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      assert get_resp_header(conn, "x-frame-options") == ["SAMEORIGIN"]
      # A page that is packed could not be changed.
      assert_received {:editor_request, %{"headers" => headers}}
      refute Map.has_key?(headers, "accept-encoding")
    end

    test "is passed on as it is when it is not as expected", %{conn: conn, folder: folder} do
      EditorUpstream.page("<html>another editor</html>")

      assert capture_log(fn ->
               assert conn |> open(folder) |> html_response(200) == "<html>another editor</html>"
             end) =~ "not as expected"
    end

    test "is passed on as it is when preferences are not kept", %{conn: conn} = context do
      EditorUpstream.configure(context.socket)
      EditorUpstream.page(@start)
      assert conn |> open(context.folder) |> html_response(200) == @start
      assert conn |> get(@path) |> json_response(404)
    end
  end
end
