defmodule JosephWeb.EditorProxy.PreferencesTest do
  use JosephWeb.ConnCase

  import ExUnit.CaptureLog

  alias Joseph.Editor.Preferences
  alias Joseph.EditorUpstream
  alias Joseph.Paths
  alias Joseph.Repo
  alias Joseph.Workspaces.Workspace

  @path "/vscode/joseph-preferences"
  @start ~s(<script type="module" src="/vscode/oss-dev/static/out/vs/code/browser/workbench/workbench.js"></script>)

  setup %{conn: conn} do
    # Not ExUnit's tmp_dir, which two runs in one checkout share.
    tmp = Path.join(System.tmp_dir!(), "ed-preferences-#{System.unique_integer([:positive])}")
    File.mkdir!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)

    EditorUpstream.start()
    socket = Joseph.Editor.socket()
    EditorUpstream.configure(socket, preferences_dir: Path.join(tmp, "p"))

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("sec-fetch-site", "same-origin")

    %{conn: conn, socket: socket, tmp_dir: tmp}
  end

  defp from_here(conn), do: put_req_header(conn, "origin", JosephWeb.Endpoint.url())

  defp exchange(conn, files, known \\ %{}) do
    conn |> from_here() |> post(@path, Jason.encode!(Map.put(known, :files, files)))
  end

  test "a browser saves a preference and another gets it", %{conn: conn} do
    answer = exchange(conn, %{"settings.json" => %{text: "{}"}})

    assert %{"store" => store, "saves" => 1, "refused" => refused, "files" => files} =
             json_response(answer, 200)

    assert %{"settings.json" => %{"rev" => rev} = file} = files
    assert refused == %{}
    refute Map.has_key?(file, "text")

    assert get_resp_header(answer, "cache-control") == ["private, no-store"]
    assert get_resp_header(answer, "content-security-policy") == ["sandbox"]
    assert get_resp_header(answer, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(answer, "x-accel-buffering") == ["no"]

    assert conn |> exchange(%{}) |> json_response(200) == %{
             "store" => store,
             "saves" => 1,
             "refused" => %{},
             "files" => %{"settings.json" => %{"text" => "{}", "rev" => rev}}
           }

    sent = %{"settings.json" => %{text: nil, base: rev}}
    known = %{store: store, saves: 1}
    assert %{"files" => files} = conn |> exchange(sent, known) |> json_response(200)
    assert files == %{}
    refute_received {:editor_request, _}
  end

  test "a device that was not used for 30 days gets and saves nothing", %{
    conn: conn,
    device: device
  } do
    then = Joseph.DeviceHelpers.unused(device)
    refused = exchange(conn, %{"settings.json" => %{text: "{}"}})
    assert response(refused, 401)
    assert Joseph.DeviceHelpers.last_used(device) == then

    Joseph.DeviceHelpers.almost_unused(device)
    assert %{"files" => files} = conn |> exchange(%{}) |> json_response(200)
    assert files == %{}
  end

  test "it is refused what the rest of the editor is", %{conn: conn, device: device} do
    body = Jason.encode!(%{files: %{"settings.json" => %{text: "{}"}}})

    capture_log(fn ->
      assert conn |> post(@path, body) |> response(403)

      # A page served from a project is sandboxed: its origin is "null".
      for origin <- ["https://evil.example", "null", "https://vscode-cdn.net"] do
        assert conn |> put_req_header("origin", origin) |> post(@path, body) |> response(403)
      end

      for site <- ["cross-site", "same-site", "none"] do
        conn = conn |> from_here() |> put_req_header("sec-fetch-site", site)
        assert conn |> post(@path, body) |> response(403)
      end

      page =
        conn
        |> put_req_header("sec-fetch-dest", "document")
        |> put_req_header("sec-fetch-mode", "navigate")

      assert page |> get(@path) |> response(403)

      assert build_conn()
             |> put_req_header("content-type", "application/json")
             |> put_req_header("sec-fetch-site", "same-origin")
             |> from_here()
             |> post(@path, body)
             |> response(401)

      Joseph.Auth.revoke_device(device.id)
      assert conn |> exchange(%{}) |> response(401)
    end)

    assert Preferences.all() == {:ok, %{}}
    refute_received {:editor_request, _}
  end

  test "it is shut while the editor is", %{conn: conn} do
    capture_log(fn -> Joseph.Editor.Guard.restart() end)
    assert conn |> exchange(%{}) |> response(503)
  end

  # The request is let in and then waits for the store, as behind a slow
  # disk, while the device is logged out or the editor shut.
  for {how, status} <- [logged_out: 401, held: 503] do
    test "a request that waited for the store does nothing once #{how}", context do
      %{conn: conn, tmp_dir: tmp, device: device} = context
      {:ok, _} = Preferences.exchange(%{"settings.json" => %{"text" => "secret"}}, %{})
      test = self()
      dir = Path.join(tmp, "p")

      holder =
        spawn_link(fn ->
          :global.trans({{Preferences, dir}, self()}, fn ->
            send(test, :waiting)
            receive do: (:go -> :ok)
          end)
        end)

      assert_receive :waiting
      request = Task.async(fn -> exchange(conn, %{"tasks.json" => %{text: "{}"}}) end)
      ref = Process.monitor(request.pid)
      refute_receive {:DOWN, ^ref, _, _, _}, 100
      stop(unquote(how), device)
      send(holder, :go)

      conn = Task.await(request, 15_000)
      assert json_response(conn, unquote(status)) == %{"error" => "stopped"}
      assert Preferences.all() == {:ok, %{"settings.json" => "secret"}}
    end

    test "an answer is cut off part way once #{how}", %{conn: conn, device: device} do
      text = String.duplicate("a", 200_000)
      {:ok, _} = Preferences.exchange(%{"settings.json" => %{"text" => text}}, %{})
      how = unquote(how)

      conn =
        Plug.Adapters.Test.Conn.conn(%Plug.Conn{}, :post, @path, ~s({"files":{}}))
        |> Plug.Conn.assign(:current_device, conn.assigns[:current_device] || device)
        |> Joseph.StoppingAdapter.wrap(fn -> stop(how, device) end)

      assert_raise JosephWeb.EditorProxy.Error, fn ->
        JosephWeb.EditorProxy.Preferences.call(conn)
      end

      assert_received {:piece, first}
      assert byte_size(first) < 100_000
      refute_received {:piece, _}
    end
  end

  defp stop(:logged_out, device) do
    # The device alone, so that it is the device that is looked at.
    Repo.update!(Ecto.Changeset.change(device, revoked_at: DateTime.utc_now()))
  end

  defp stop(:held, _device), do: capture_log(fn -> Joseph.Editor.Guard.restart() end)

  test "what is not a preference is refused", %{conn: conn} do
    log =
      capture_log(fn ->
        answer = conn |> exchange(%{"../x.json" => %{text: "{}"}}) |> json_response(200)
        assert answer["refused"] == %{"../x.json" => "invalid"}
      end)

    # A snippet file's name is the user's own.
    assert log =~ "a preference was not saved (invalid)"
    refute log =~ "x.json"

    conn = from_here(conn)

    for body <- ["{", "[]", "{}", ~s({"files":1}), ~s({"files":{"settings.json":1}})] do
      assert conn |> post(@path, body) |> json_response(400)
    end

    assert conn |> post(@path, String.duplicate("a", 13_000_000)) |> json_response(413)

    for method <- [:put, :delete],
        do: assert(json_response(dispatch(conn, @endpoint, method, @path), 405))

    assert conn |> get(@path) |> json_response(405)
  end

  test "a folder that cannot be used is an error and not an empty answer", %{
    conn: conn,
    tmp_dir: tmp
  } do
    File.mkdir_p!(Path.join(tmp, "p/settings.json"))
    log = capture_log(fn -> assert conn |> exchange(%{}) |> json_response(500) end)
    assert log =~ "the preferences cannot be kept (:unreadable)"

    File.rm_rf!(Path.join(tmp, "p"))
    File.ln_s!("elsewhere", Path.join(tmp, "p"))
    log = capture_log(fn -> assert conn |> exchange(%{}) |> json_response(500) end)
    assert log =~ "is a symbolic link"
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
      assert conn |> exchange(%{}) |> json_response(404)
    end
  end
end
