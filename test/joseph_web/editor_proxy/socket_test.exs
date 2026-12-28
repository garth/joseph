defmodule JosephWeb.EditorProxy.SocketTest do
  @moduledoc """
  The editor's websocket through the proxy, over real sockets: the
  endpoint is served on a port of this test's own, the stand-in editor on
  a Unix socket, and a websocket client plays the browser.
  """

  use JosephWeb.ConnCase

  import ExUnit.CaptureLog
  import Joseph.DeviceHelpers

  alias Joseph.EditorUpstream

  # The app's own origin, as the endpoint is configured. The port the
  # test serves on is another, as it is behind a proxy.
  @origin {"origin", "http://localhost:4002"}

  setup do
    socket = EditorUpstream.start()

    server =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: JosephWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
          id: :editor_proxy_endpoint
        )
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    # A session cookie as a browser holds it, from a real login.
    "/login/link/" <> token = URI.parse(Joseph.Auth.create_login_link().url).path
    login = post(build_conn(), ~p"/login/link", login: %{token: token})
    cookie = {"cookie", "_joseph_key=" <> login.resp_cookies["_joseph_key"].value}

    assert elem(@origin, 1) == JosephWeb.Endpoint.url()

    %{port: port, cookie: cookie, socket: socket}
  end

  # A second logged-in browser: its cookie and its device.
  defp another_browser do
    "/login/link/" <> token = URI.parse(Joseph.Auth.create_login_link().url).path
    before = MapSet.new(Joseph.Auth.list_devices(), & &1.id)
    login = post(build_conn(), ~p"/login/link", login: %{token: token})
    [device] = Enum.reject(Joseph.Auth.list_devices(), &MapSet.member?(before, &1.id))
    {{"cookie", "_joseph_key=" <> login.resp_cookies["_joseph_key"].value}, device}
  end

  # Opens a websocket as a browser would: `{:ok, client}` or
  # `{:refused, status}`.
  defp open(port, path, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive, protocols: [:http1])
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, headers)
    {conn, status, resp_headers, data} = answer(conn, ref, nil, nil, "")

    case Mint.WebSocket.new(conn, ref, status, resp_headers) do
      {:ok, conn, websocket} ->
        {:ok, websocket, frames} = Mint.WebSocket.decode(websocket, data)
        {:ok, %{conn: conn, ref: ref, websocket: websocket, buffer: frames}}

      {:error, _conn, _reason} ->
        {:refused, status}
    end
  end

  # The first frame can come in the same read as the headers, so what
  # follows them is kept.
  defp answer(conn, _ref, status, headers, data) when status != nil and headers != nil,
    do: {conn, status, headers, data}

  defp answer(conn, ref, status, headers, data) do
    {:ok, conn, responses} = Mint.WebSocket.recv(conn, 0, 5_000)

    {status, headers, data} =
      Enum.reduce(responses, {status, headers, data}, fn
        {:status, ^ref, status}, {_, headers, data} -> {status, headers, data}
        {:headers, ^ref, headers}, {status, _, data} -> {status, headers, data}
        {:data, ^ref, more}, {status, headers, data} -> {status, headers, data <> more}
        _other, acc -> acc
      end)

    answer(conn, ref, status, headers, data)
  end

  defp say(client, frame) do
    {:ok, websocket, data} = Mint.WebSocket.encode(client.websocket, frame)
    {:ok, conn} = Mint.WebSocket.stream_request_body(client.conn, client.ref, data)
    %{client | conn: conn, websocket: websocket}
  end

  # The next frame from the proxy, and the client to go on with.
  defp frame(%{buffer: [frame | rest]} = client), do: {frame, %{client | buffer: rest}}

  defp frame(client) do
    {:ok, conn, responses} = Mint.WebSocket.recv(client.conn, 0, 5_000)
    data = for {:data, _ref, data} <- responses, into: "", do: data
    {:ok, websocket, frames} = Mint.WebSocket.decode(client.websocket, data)
    frame(%{client | conn: conn, websocket: websocket, buffer: frames})
  end

  test "a logged-in browser's websocket reaches the editor and frames pass both ways", %{
    port: port,
    cookie: {"cookie", session} = cookie
  } do
    path = "/vscode/oss-dev?reconnectionToken=abc&reconnection=false"

    {:ok, client} =
      open(port, path, [
        @origin,
        {"cookie", session <> "; vscode-theme=dark; vscode.nls.locale=de"}
      ])

    # The editor's first frame says what reached it.
    {{:text, account}, client} = frame(client)
    account = Jason.decode!(account)
    assert account["path"] == "/vscode/oss-dev"
    assert account["query"] == "reconnectionToken=abc&reconnection=false"
    assert account["headers"]["cookie"] == "vscode.nls.locale=de"
    assert account["headers"]["origin"] == "http://localhost:4002"
    # No extension is agreed with the editor on the browser's behalf.
    refute Map.has_key?(account["headers"], "sec-websocket-extensions")

    client = say(client, {:text, "héllo"})
    assert {{:text, "héllo"}, client} = frame(client)

    blob = :crypto.strong_rand_bytes(1_500_000)
    client = say(client, {:binary, blob})
    assert {{:binary, ^blob}, client} = frame(client)

    # The editor's ping is answered by the proxy and goes no further.
    client = say(client, {:text, "ping"})
    client = say(client, {:text, "after"})
    assert {{:text, "after"}, client} = frame(client)

    # The editor's close reaches the browser with its code.
    client = say(client, {:text, "close"})
    assert {{:close, 4001, "asked"}, _client} = frame(client)

    # With only the session cookie, the editor is sent no cookie at all.
    {:ok, client} = open(port, path, [@origin, cookie])
    {{:text, account}, _client} = frame(client)
    refute Map.has_key?(Jason.decode!(account)["headers"], "cookie")
  end

  test "revoking the device closes its open websocket", %{port: port, cookie: cookie} do
    {:ok, client} = open(port, "/vscode/oss-dev", [@origin, cookie])
    {{:text, _account}, client} = frame(client)

    [device] = Enum.filter(Joseph.Auth.list_devices(), &(&1.name == "Browser"))
    capture_log(fn -> Joseph.Auth.revoke_device(device.id) end)

    # The editor is shut before the device is revoked, so that is the
    # first thing its websocket hears.
    assert {{:close, 1012, _reason}, _client} = frame(client)
    assert open(port, "/vscode/oss-dev", [@origin, cookie]) == {:refused, 401}
  end

  # Finding 3 of the review of PR 181: closing the websocket ended nothing
  # in the editor, where a terminal went on running and another browser
  # could take it up. A logout now restarts the editor, and until it has
  # restarted no browser talks to the old one.
  test "a logout closes every browser's websocket and has the editor restarted", %{
    port: port,
    cookie: cookie,
    socket: socket
  } do
    file = Path.join(System.tmp_dir!(), "ed-restart-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(file) end)
    EditorUpstream.configure(socket, restart_file: file, restart_poll: 10)

    {other, gone} = another_browser()
    {:ok, mine} = open(port, "/vscode/oss-dev", [@origin, cookie])
    {{:text, _account}, mine} = frame(mine)
    {:ok, theirs} = open(port, "/vscode/oss-dev", [@origin, other])
    {{:text, _account}, theirs} = frame(theirs)

    capture_log(fn -> Joseph.Auth.revoke_device(gone.id) end)
    assert File.exists?(file)

    assert {{:close, 1012, _reason}, _client} = frame(theirs)
    assert {{:close, 1012, _reason}, _client} = frame(mine)

    # The old editor is still there, and nobody is let back in to it.
    assert open(port, "/vscode/oss-dev", [@origin, cookie]) == {:refused, 503}
    assert open(port, "/vscode/oss-dev", [@origin, other]) == {:refused, 401}

    capture_log(fn ->
      EditorUpstream.restart(socket)
      wait_until(fn -> not Joseph.Editor.Guard.held?() end)
    end)

    {:ok, again} = open(port, "/vscode/oss-dev", [@origin, cookie])
    assert {{:text, _account}, _client} = frame(again)
  end

  defp wait_until(check, tries \\ 200) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("the condition never held")
      true -> Process.sleep(10) && wait_until(check, tries - 1)
    end
  end

  # Finding 4: the proxy checked the device, and the handler subscribed to
  # its logout only afterwards, so a logout in between was never heard.
  test "a device logged out just before the websocket opens gets none" do
    {_cookie, device} = another_browser()

    state = %{
      socket: Joseph.Editor.socket(),
      target: "/vscode/oss-dev",
      headers: [],
      device: device.id
    }

    # Revoked with no word sent, as one that came before the subscription.
    Joseph.Repo.update_all(Joseph.Auth.Device, set: [revoked_at: DateTime.utc_now()])

    assert {:stop, :normal, {1008, _reason}, %{mint: nil}} =
             JosephWeb.EditorProxy.Socket.init(state)

    refute_received {:editor_request, _}
  end

  test "a websocket that opens as the editor is shut for a restart gets none", %{cookie: cookie} do
    [device] = Enum.filter(Joseph.Auth.list_devices(), &(&1.name == "Browser"))
    {"cookie", _} = cookie

    state = %{
      socket: Joseph.Editor.socket(),
      target: "/vscode/oss-dev",
      headers: [],
      device: device.id
    }

    capture_log(fn -> assert Joseph.Editor.Guard.restart() == :asked end)

    assert {:stop, :normal, {1012, _reason}, %{mint: nil}} =
             JosephWeb.EditorProxy.Socket.init(state)

    refute_received {:editor_request, _}
  end

  test "an open websocket's device is looked up again, in case its logout was never heard", %{
    port: port,
    cookie: cookie,
    socket: socket
  } do
    EditorUpstream.configure(socket, recheck: 30)
    {:ok, client} = open(port, "/vscode/oss-dev", [@origin, cookie])
    {{:text, _account}, client} = frame(client)

    # Still there after a few looks.
    Process.sleep(100)
    client = say(client, {:text, "still here"})
    assert {{:text, "still here"}, client} = frame(client)

    Joseph.Repo.update_all(Joseph.Auth.Device, set: [revoked_at: DateTime.utc_now()])
    assert {{:close, 1008, _reason}, _client} = frame(client)
  end

  test "an open websocket is use of its device, and does not bring back one that is logged out",
       %{port: port, socket: socket} do
    {cookie, device} = another_browser()
    EditorUpstream.configure(socket, recheck: 30)
    {:ok, client} = open(port, "/vscode/oss-dev", [@origin, cookie])
    {{:text, _account}, client} = frame(client)

    almost_unused(device)
    Process.sleep(150)
    assert just_used?(device)

    then = unused(device)
    assert {{:close, 1008, _reason}, _client} = frame(client)
    assert last_used(device) == then
    assert {:refused, 401} = open(port, "/vscode/oss-dev", [@origin, cookie])
  end

  test "opening a websocket is use of its device", %{port: port, socket: socket} do
    {cookie, device} = another_browser()
    EditorUpstream.configure(socket, recheck: 60_000)
    almost_unused(device)

    {:ok, client} = open(port, "/vscode/oss-dev", [@origin, cookie])
    {{:text, _account}, _client} = frame(client)
    assert just_used?(device)
  end

  test "a frame from a device whose logout was never heard is not passed on", %{
    port: port,
    cookie: cookie,
    socket: socket
  } do
    EditorUpstream.configure(socket, frame_recheck: 0)
    {:ok, client} = open(port, "/vscode/oss-dev", [@origin, cookie])
    {{:text, _account}, client} = frame(client)
    client = say(client, {:text, "still here"})
    assert {{:text, "still here"}, client} = frame(client)

    Joseph.Repo.update_all(Joseph.Auth.Device, set: [revoked_at: DateTime.utc_now()])
    client = say(client, {:text, "typed after the logout"})
    assert {{:close, 1008, _reason}, _client} = frame(client)
    assert_received {:editor_frame, "still here"}
    refute_received {:editor_frame, "typed after the logout"}
  end

  # The look before the editor was asked counted as fresh once the editor
  # had answered, however long that took, and what came with the answer
  # was passed on before a waiting logout was heard.
  test "a logout while the editor answers the upgrade passes no frame", %{
    port: port,
    cookie: cookie
  } do
    {:ok, client} = open(port, "/vscode/logged-out-handshake", [@origin, cookie])
    assert {{:close, 1008, _reason}, _client} = frame(client)
  end

  test "a restart while the editor answers the upgrade passes no frame", %{
    port: port,
    cookie: cookie
  } do
    capture_log(fn ->
      {:ok, client} = open(port, "/vscode/held-handshake", [@origin, cookie])
      assert {{:close, 1012, _reason}, _client} = frame(client)
    end)
  end

  # The Copilot review's last item: the editor going away with no close
  # frame left the browser's side open.
  test "the editor going away without a word closes the browser's side", %{
    port: port,
    cookie: cookie
  } do
    {:ok, client} = open(port, "/vscode/oss-dev", [@origin, cookie])
    {{:text, _account}, client} = frame(client)

    client = say(client, {:text, "die"})
    assert {{:close, 1011, _reason}, _client} = frame(client)
  end

  test "the editor stopping closes the browser's side", %{port: port, cookie: cookie} do
    {:ok, client} = open(port, "/vscode/oss-dev", [@origin, cookie])
    {{:text, _account}, client} = frame(client)

    EditorUpstream.stop()
    assert {{:close, _code, _reason}, _client} = frame(client)
  end

  test "no websocket without a login", %{port: port} do
    assert open(port, "/vscode/oss-dev", [@origin]) == {:refused, 401}

    assert open(port, "/vscode/oss-dev", [@origin, {"cookie", "_joseph_key=made-up"}]) ==
             {:refused, 401}

    refute_received {:editor_request, _}
  end

  test "no websocket from another origin, or from none, even when logged in", %{
    port: port,
    cookie: cookie
  } do
    capture_log(fn ->
      assert open(port, "/vscode/oss-dev", [cookie]) == {:refused, 403}

      for origin <- [
            "https://evil.example",
            "http://localhost.evil.example:4002",
            "null",
            # The same host on another scheme or port is another origin.
            "https://localhost:4002",
            "http://localhost",
            "http://localhost:#{port}"
          ] do
        assert open(port, "/vscode/oss-dev", [{"origin", origin}, cookie]) == {:refused, 403},
               origin
      end

      # A browser that sends fetch metadata on a websocket says where it
      # began, and that is held to as well.
      assert open(port, "/vscode/oss-dev", [@origin, cookie, {"sec-fetch-site", "cross-site"}]) ==
               {:refused, 403}

      # Said twice, it once read as not said at all, which a websocket
      # may do. No browser says it twice, so nothing is passed for it.
      for said <- [
            [{"sec-fetch-site", "cross-site"}, {"sec-fetch-site", "same-origin"}],
            [{"sec-fetch-site", "same-origin"}, {"sec-fetch-site", "cross-site"}],
            [{"sec-fetch-site", "same-origin"}, {"sec-fetch-site", "same-origin"}],
            [{"sec-fetch-site", "same-origin, cross-site"}],
            [{"sec-fetch-site", "cross-site, same-origin"}]
          ] do
        assert open(port, "/vscode/oss-dev", [@origin, cookie | said]) == {:refused, 403},
               inspect(said)
      end
    end)

    assert {:ok, _client} =
             open(port, "/vscode/oss-dev", [@origin, cookie, {"sec-fetch-site", "same-origin"}])

    assert_receive {:editor_request, _}, 1_000

    refute_received {:editor_request, _}
  end

  test "a path that is not written plainly gets no websocket", %{port: port, cookie: cookie} do
    assert open(port, "/vscode/../live/websocket", [@origin, cookie]) == {:refused, 400}
    refute_received {:editor_request, _}
  end

  test "a request that only claims to be a websocket is refused, not passed on", %{conn: conn} do
    conn =
      conn
      |> put_req_header("upgrade", "websocket")
      |> put_req_header("origin", "http://localhost:4002")
      |> put_req_header("content-type", "application/octet-stream")
      |> post("/vscode/oss-dev", "")

    assert response(conn, 400) =~ "not a websocket"
    refute_received {:editor_request, _}
  end

  test "with the editor away, the websocket closes at once", %{port: port, cookie: cookie} do
    EditorUpstream.configure(Path.join(System.tmp_dir!(), "ed-nobody.sock"))

    log =
      capture_log(fn ->
        {:ok, client} = open(port, "/vscode/oss-dev", [@origin, cookie])
        assert {{:close, 1011, _reason}, _client} = frame(client)
      end)

    assert log =~ "refused a websocket"
  end

  test "with no editor configured there is no websocket", %{port: port, cookie: cookie} do
    EditorUpstream.configure(nil)
    assert open(port, "/vscode/oss-dev", [@origin, cookie]) == {:refused, 404}
  end
end
