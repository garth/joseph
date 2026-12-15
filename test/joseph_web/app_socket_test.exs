defmodule JosephWeb.AppSocketTest do
  @moduledoc """
  The Android app's websocket over real sockets: the endpoint is served
  on a port of this test's own and a websocket client plays the app.
  """

  use JosephWeb.ConnCase

  import ExUnit.CaptureLog
  import Joseph.PhoneHelpers

  alias Joseph.Auth
  alias Joseph.Phone

  @path "/app/socket"

  setup do
    server =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: JosephWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
          id: :app_socket_endpoint
        )
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    device = device()
    {public, private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)

    %{port: port, phone: device, private: private}
  end

  defp configure(settings) do
    before = Application.get_env(:joseph, :phone)
    Application.put_env(:joseph, :phone, settings)

    on_exit(fn ->
      if before,
        do: Application.put_env(:joseph, :phone, before),
        else: Application.delete_env(:joseph, :phone)
    end)
  end

  # Opens a websocket as the app does: `{:ok, client}` or
  # `{:refused, status}`. The server speaks first, so its first frame can
  # arrive with its answer to the upgrade, and is kept.
  defp open(port, headers \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive, protocols: [:http1])
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, @path, headers)
    {conn, status, resp_headers, early} = answer(conn, ref, {nil, nil, ""})

    case Mint.WebSocket.new(conn, ref, status, resp_headers) do
      {:ok, conn, websocket} ->
        {:ok, websocket, frames} = Mint.WebSocket.decode(websocket, early)
        {:ok, %{conn: conn, ref: ref, websocket: websocket, buffer: frames}}

      {:error, _conn, _reason} ->
        {:refused, status}
    end
  end

  defp answer(conn, _ref, {status, headers, early}) when status != nil and headers != nil,
    do: {conn, status, headers, early}

  defp answer(conn, ref, acc) do
    {:ok, conn, responses} = Mint.WebSocket.recv(conn, 0, 5_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, status}, {_, headers, early} -> {status, headers, early}
        {:headers, ^ref, headers}, {status, _, early} -> {status, headers, early}
        {:data, ^ref, data}, {status, headers, early} -> {status, headers, early <> data}
        _other, acc -> acc
      end)

    answer(conn, ref, acc)
  end

  defp say(client, frame) do
    {:ok, websocket, data} = Mint.WebSocket.encode(client.websocket, frame)
    {:ok, conn} = Mint.WebSocket.stream_request_body(client.conn, client.ref, data)
    %{client | conn: conn, websocket: websocket}
  end

  defp tell(client, message), do: say(client, {:text, Jason.encode!(message)})

  # The next frame from the server, and the client to go on with.
  defp frame(%{buffer: [frame | rest]} = client), do: {frame, %{client | buffer: rest}}

  defp frame(client) do
    {:ok, conn, responses} = Mint.WebSocket.recv(client.conn, 0, 5_000)
    data = for {:data, _ref, data} <- responses, into: "", do: data
    {:ok, websocket, frames} = Mint.WebSocket.decode(client.websocket, data)
    frame(%{client | conn: conn, websocket: websocket, buffer: frames})
  end

  defp message(client) do
    {{:text, text}, client} = frame(client)
    {Jason.decode!(text), client}
  end

  # Opens a websocket and answers the challenge with `private`'s
  # signature, as `device`.
  defp join(port, device, private, extra \\ %{}) do
    {:ok, client} = open(port)
    {%{"type" => "challenge", "nonce" => nonce, "v" => 1}, client} = message(client)

    auth =
      Map.merge(
        %{type: "auth", device: device.id, signature: sign(private, device.id, nonce)},
        extra
      )

    tell(client, auth)
  end

  defp wait_until(check, tries \\ 100) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("the condition never held")
      true -> Process.sleep(10) && wait_until(check, tries - 1)
    end
  end

  test "the app answers the challenge with its key and is connected", %{
    port: port,
    phone: device,
    private: private
  } do
    Phone.subscribe()
    client = join(port, device, private, %{app: "0.2.0"})

    assert {%{"type" => "ready", "ping" => 45}, client} = message(client)
    assert Phone.connected?(device.id)
    assert %{connected: true, app_version: "0.2.0"} = Phone.status(device.id)
    device_id = device.id
    assert_receive {:phone_changed, ^device_id}

    # A message of a kind this version does not know is passed over.
    client = tell(client, %{type: "something-newer", data: [1, 2, 3]})
    client = say(client, {:ping, "still there"})
    assert {{:pong, "still there"}, client} = frame(client)

    # The app closing its side is noted.
    say(client, {:close, 1000, ""})
    wait_until(fn -> not Phone.connected?(device.id) end)
    assert %{connected: false, disconnected_at: %DateTime{}} = Phone.status(device.id)
  end

  test "a request that names an origin, as every browser's does, is refused", %{port: port} do
    assert {:refused, 403} = open(port, [{"origin", JosephWeb.Endpoint.url()}])
    assert {:refused, 403} = open(port, [{"origin", "https://elsewhere.example"}])
    assert {:refused, 403} = open(port, [{"origin", "null"}])
  end

  test "a request that is not a websocket's is refused, and reads no session", %{conn: conn} do
    conn = get(conn, @path)
    assert response(conn, 400) =~ "not a websocket"
  end

  test "a wrong signature is refused with 4001, and nothing is said of why", %{
    port: port,
    phone: device
  } do
    {_public, other} = key_pair()

    log =
      capture_log(fn ->
        client = join(port, device, other)
        assert {{:close, 4001, "refused"}, _client} = frame(client)
      end)

    refute Phone.connected?(device.id)
    refute log =~ device.id
  end

  test "an unknown device, and one that is no ID at all, are refused the same way", %{
    port: port,
    private: private
  } do
    capture_log(fn ->
      client = join(port, %{id: Ecto.UUID.generate()}, private)
      assert {{:close, 4001, "refused"}, _client} = frame(client)

      client = join(port, %{id: "../../etc/passwd"}, private)
      assert {{:close, 4001, "refused"}, _client} = frame(client)
    end)
  end

  test "a signature from an earlier connection's challenge is no use on a new one", %{
    port: port,
    phone: device,
    private: private
  } do
    {:ok, first} = open(port)
    {%{"nonce" => nonce}, _first} = message(first)
    signature = sign(private, device.id, nonce)

    {:ok, second} = open(port)
    {%{"nonce" => other}, second} = message(second)
    assert other != nonce

    capture_log(fn ->
      second = tell(second, %{type: "auth", device: device.id, signature: signature})
      assert {{:close, 4001, "refused"}, _second} = frame(second)
    end)
  end

  test "anything but an answer to the challenge closes the connection", %{port: port} do
    for first <- [
          {:text, Jason.encode!(%{type: "hello"})},
          {:text, "not json"},
          {:text, Jason.encode!(%{type: "auth", device: 7, signature: "AAAA"})},
          {:text, Jason.encode!(%{type: "auth", device: Ecto.UUID.generate()})},
          {:binary, <<1, 2, 3>>}
        ] do
      {:ok, client} = open(port)
      {%{"type" => "challenge"}, client} = message(client)
      client = say(client, first)
      assert {{:close, 1008, _reason}, _client} = frame(client)
    end
  end

  test "an app that does not answer in time is dropped", %{port: port} do
    configure(auth_timeout: 50)
    {:ok, client} = open(port)
    {%{"type" => "challenge"}, client} = message(client)
    assert {{:close, 1008, "no answer to the challenge"}, _client} = frame(client)
  end

  test "the server pings a connected app", %{port: port, phone: device, private: private} do
    configure(ping: 30)
    client = join(port, device, private)
    {%{"type" => "ready"}, client} = message(client)
    assert {{:ping, ""}, client} = frame(client)
    assert {{:ping, ""}, _client} = frame(client)
  end

  test "logging the device out closes its app's connection with 4001", %{
    port: port,
    phone: device,
    private: private
  } do
    client = join(port, device, private)
    {%{"type" => "ready"}, client} = message(client)

    Auth.revoke_device(device.id)

    assert {{:close, 4001, "logged out"}, _client} = frame(client)
    wait_until(fn -> not Phone.connected?(device.id) end)

    # And the key is no use for a new connection.
    capture_log(fn ->
      client = join(port, device, private)
      assert {{:close, 4001, "refused"}, _client} = frame(client)
    end)
  end

  test "a revoke whose broadcast never arrived is caught by the next check", %{
    port: port,
    phone: device,
    private: private
  } do
    configure(recheck: 30)
    client = join(port, device, private)
    {%{"type" => "ready"}, client} = message(client)

    # Revoked in the database alone, with no broadcast.
    import Ecto.Query

    Joseph.Repo.update_all(from(d in Auth.Device, where: d.id == ^device.id),
      set: [revoked_at: DateTime.utc_now()]
    )

    assert {{:close, 4001, "logged out"}, _client} = frame(client)
  end

  test "forgetting the key closes the connection, and a new key keeps a new one", %{
    port: port,
    phone: device,
    private: private
  } do
    client = join(port, device, private)
    {%{"type" => "ready"}, client} = message(client)

    # A new key for the same device: the connection made with the old
    # one goes.
    {public, newer} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)
    assert {{:close, 4001, "logged out"}, _client} = frame(client)

    client = join(port, device, newer)
    {%{"type" => "ready"}, client} = message(client)

    Phone.forget(device)
    assert {{:close, 4001, "logged out"}, _client} = frame(client)
  end

  test "a newer connection of the same app replaces the earlier one", %{
    port: port,
    phone: device,
    private: private
  } do
    first = join(port, device, private)
    {%{"type" => "ready"}, first} = message(first)

    second = join(port, device, private)
    {%{"type" => "ready"}, second} = message(second)

    assert {{:close, 4002, "replaced"}, _first} = frame(first)

    # The newer one is still counted, and still answers.
    wait_until(fn -> length(Registry.lookup(Joseph.Phone.Registry, device.id)) == 1 end)
    assert Phone.connected?(device.id)
    second = say(second, {:ping, "x"})
    assert {{:pong, "x"}, _second} = frame(second)
  end

  test "another device's app is left alone by all of this", %{
    port: port,
    phone: device,
    private: private
  } do
    other = device("Another phone")
    {public, other_private} = key_pair()
    {:ok, _} = Phone.enrol(other, public)

    client = join(port, other, other_private)
    {%{"type" => "ready"}, client} = message(client)

    mine = join(port, device, private)
    {%{"type" => "ready"}, _mine} = message(mine)
    Auth.revoke_device(device.id)
    Phone.forget(device)

    client = say(client, {:ping, "x"})
    assert {{:pong, "x"}, _client} = frame(client)
    assert Phone.connected?(other.id)
  end
end
