defmodule JosephWeb.EditorProxy.SocketTest do
  @moduledoc """
  The editor's websocket through the proxy, over real sockets: the
  endpoint is served on a port of this test's own, the stand-in editor on
  a Unix socket, and a websocket client plays the browser.
  """

  use JosephWeb.ConnCase

  import ExUnit.CaptureLog

  alias Joseph.EditorUpstream

  @origin {"origin", "http://localhost"}

  setup do
    EditorUpstream.start()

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

    %{port: port, cookie: cookie}
  end

  # Opens a websocket as a browser would: `{:ok, client}` or
  # `{:refused, status}`.
  defp open(port, path, headers) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive, protocols: [:http1])
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, headers)
    {conn, status, resp_headers} = answer(conn, ref, nil, nil)

    case Mint.WebSocket.new(conn, ref, status, resp_headers) do
      {:ok, conn, websocket} -> {:ok, %{conn: conn, ref: ref, websocket: websocket, buffer: []}}
      {:error, _conn, _reason} -> {:refused, status}
    end
  end

  defp answer(conn, _ref, status, headers) when status != nil and headers != nil,
    do: {conn, status, headers}

  defp answer(conn, ref, status, headers) do
    {:ok, conn, responses} = Mint.WebSocket.recv(conn, 0, 5_000)

    {status, headers} =
      Enum.reduce(responses, {status, headers}, fn
        {:status, ^ref, status}, {_, headers} -> {status, headers}
        {:headers, ^ref, headers}, {status, _} -> {status, headers}
        _other, acc -> acc
      end)

    answer(conn, ref, status, headers)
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
      open(port, path, [@origin, {"cookie", session <> "; vscode-theme=dark"}])

    # The editor's first frame says what reached it.
    {{:text, account}, client} = frame(client)
    account = Jason.decode!(account)
    assert account["path"] == "/vscode/oss-dev"
    assert account["query"] == "reconnectionToken=abc&reconnection=false"
    assert account["headers"]["cookie"] == "vscode-theme=dark"
    assert account["headers"]["origin"] == "http://localhost"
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
    Joseph.Auth.revoke_device(device.id)

    assert {{:close, 1008, _reason}, _client} = frame(client)
    assert open(port, "/vscode/oss-dev", [@origin, cookie]) == {:refused, 401}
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

      for origin <- ["https://evil.example", "http://localhost.evil.example", "null"] do
        assert open(port, "/vscode/oss-dev", [{"origin", origin}, cookie]) == {:refused, 403}
      end
    end)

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
      |> put_req_header("origin", "http://localhost")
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
