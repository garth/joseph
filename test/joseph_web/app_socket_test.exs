defmodule JosephWeb.AppSocketTest do
  @moduledoc """
  The Android app's websocket over real sockets: the endpoint is served
  on a port of this test's own and a websocket client plays the app.
  """

  use JosephWeb.ConnCase

  import ExUnit.CaptureLog
  import Joseph.DeviceHelpers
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

    # The test before this one may have left connections that had not
    # said who they were. They end with its process, a moment after it.
    wait_until(fn -> Registry.count_match(Joseph.Phone.Registry, :challenge, :_) == 0 end)

    device = device()
    {public, private} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)

    %{port: port, phone: device, pair: {public, private}}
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

  # Opens a websocket and answers the challenge as the app that holds
  # the key pair `{public, private}`.
  defp join(port, {public, private}, extra \\ %{}) do
    {:ok, client} = open(port)
    {%{"type" => "challenge", "nonce" => nonce, "v" => 1}, client} = message(client)

    auth =
      Map.merge(
        %{type: "auth", key: public, origin: origin(), signature: sign(private, nonce)},
        extra
      )

    tell(client, auth)
  end

  # One frame as a client sends it, masked, with the bits that say whether
  # the message goes on: what a websocket library does not let a caller
  # write.
  defp raw_frame(opcode, payload, final?) do
    mask = :crypto.strong_rand_bytes(4)
    first = if(final?, do: 0x80, else: 0) + opcode

    length =
      case byte_size(payload) do
        size when size < 126 -> <<1::1, size::7>>
        size when size < 65_536 -> <<1::1, 126::7, size::16>>
        size -> <<1::1, 127::7, size::64>>
      end

    masked =
      payload
      |> :binary.bin_to_list()
      |> Enum.with_index()
      |> Enum.map(fn {byte, index} -> Bitwise.bxor(byte, :binary.at(mask, rem(index, 4))) end)
      |> :binary.list_to_bin()

    <<first>> <> length <> mask <> masked
  end

  defp write(client, bytes) do
    {:ok, conn} = Mint.WebSocket.stream_request_body(client.conn, client.ref, bytes)
    %{client | conn: conn}
  end

  # The connection of a device's app, and its number.
  defp connection(device) do
    [{pid, number}] = Registry.lookup(Joseph.Phone.Registry, device.id)
    {pid, number}
  end

  defp wait_until(check, tries \\ 100) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("the condition never held")
      true -> Process.sleep(10) && wait_until(check, tries - 1)
    end
  end

  test "the app answers the challenge with its key and is connected as the key's device", %{
    port: port,
    phone: device,
    pair: pair
  } do
    Phone.subscribe()
    client = join(port, pair, %{app: "0.2.0"})

    # The app names no device. The server says which one the key is for.
    device_id = device.id
    assert {%{"type" => "ready", "ping" => 45, "device" => ^device_id}, client} = message(client)
    assert Phone.connected?(device.id)
    assert %{connected: true, app_version: "0.2.0"} = Phone.status(device.id)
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
    phone: device,
    pair: {public, _private}
  } do
    {_public, other} = key_pair()

    log =
      capture_log(fn ->
        client = join(port, {public, other})
        assert {{:close, 4001, "refused"}, _client} = frame(client)
      end)

    refute Phone.connected?(device.id)
    refute log =~ device.id
    refute log =~ public
  end

  test "a key that is not enrolled is refused the same way", %{port: port} do
    client = join(port, key_pair())
    assert {{:close, 4001, "refused"}, _client} = frame(client)

    {:ok, client} = open(port)
    {%{"nonce" => _nonce}, client} = message(client)

    client =
      tell(client, %{type: "auth", key: "../../etc/passwd", origin: origin(), signature: "AA"})

    assert {{:close, 4001, "refused"}, _client} = frame(client)
  end

  test "an answer signed for another server is refused", %{port: port, pair: {public, private}} do
    {:ok, client} = open(port)
    {%{"nonce" => nonce}, client} = message(client)
    elsewhere = "https://elsewhere.example"

    client =
      tell(client, %{
        type: "auth",
        key: public,
        origin: elsewhere,
        signature: sign(private, nonce, elsewhere)
      })

    assert {{:close, 4001, "refused"}, _client} = frame(client)

    # Signed for there and offered as for here.
    {:ok, client} = open(port)
    {%{"nonce" => nonce}, client} = message(client)

    client =
      tell(client, %{
        type: "auth",
        key: public,
        origin: origin(),
        signature: sign(private, nonce, elsewhere)
      })

    assert {{:close, 4001, "refused"}, _client} = frame(client)
  end

  test "a signature from an earlier connection's challenge is no use on a new one", %{
    port: port,
    pair: {public, private}
  } do
    {:ok, first} = open(port)
    {%{"nonce" => nonce}, _first} = message(first)
    signature = sign(private, nonce)

    {:ok, second} = open(port)
    {%{"nonce" => other}, second} = message(second)
    assert other != nonce

    second = tell(second, %{type: "auth", key: public, origin: origin(), signature: signature})
    assert {{:close, 4001, "refused"}, _second} = frame(second)
  end

  test "anything but an answer to the challenge closes the connection", %{port: port} do
    for first <- [
          {:text, Jason.encode!(%{type: "hello"})},
          {:text, "not json"},
          {:text, Jason.encode!(%{type: "auth", key: 7, origin: "x", signature: "AAAA"})},
          {:text, Jason.encode!(%{type: "auth", key: "AAAA", signature: "AAAA"})},
          {:text, Jason.encode!(%{type: "auth", device: Ecto.UUID.generate(), signature: "AA"})},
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

  test "a message is 64 KB at most, whether in one frame or in pieces", %{port: port} do
    piece = String.duplicate("a", 30_000)

    # Bandit logs each as an error of the connection's.
    capture_log(fn ->
      # One frame over the limit.
      {:ok, client} = open(port)
      {%{"type" => "challenge"}, client} = message(client)
      client = write(client, raw_frame(1, String.duplicate("a", 70_000), true))
      assert {{:close, 1009, _reason}, _client} = frame(client)

      # Pieces that are each under it and over it together. The server
      # stops at the piece that passes the limit and does not wait for
      # the rest.
      {:ok, client} = open(port)
      {%{"type" => "challenge"}, client} = message(client)
      client = write(client, raw_frame(1, piece, false))
      client = write(client, raw_frame(0, piece, false))
      client = write(client, raw_frame(0, piece, false))
      assert {{:close, 1009, _reason}, _client} = frame(client)
      # The line is written as the connection ends, a moment after its
      # close frame.
      Process.sleep(50)
    end)

    # Pieces under it together are one message, and it is not an answer.
    {:ok, client} = open(port)
    {%{"type" => "challenge"}, client} = message(client)
    client = write(client, raw_frame(1, piece, false))
    client = write(client, raw_frame(0, piece, true))
    assert {{:close, 1008, "auth expected"}, _client} = frame(client)
  end

  test "only so many connections may wait to say who they are", %{port: port, pair: pair} do
    configure(max_waiting: 2)

    {:ok, first} = open(port)
    {%{"type" => "challenge"}, _first} = message(first)
    {:ok, second} = open(port)
    {%{"type" => "challenge", "nonce" => nonce}, second} = message(second)

    # A third is turned away with a code that says to come back.
    {:ok, third} = open(port)
    assert {{:close, 1013, "try again later"}, _third} = frame(third)

    # One that has answered makes room, and is not turned out for it.
    {public, private} = pair

    second =
      tell(second, %{type: "auth", key: public, origin: origin(), signature: sign(private, nonce)})

    {%{"type" => "ready"}, second} = message(second)

    {:ok, fourth} = open(port)
    assert {%{"type" => "challenge"}, _fourth} = message(fourth)
    second = say(second, {:ping, "x"})
    assert {{:pong, "x"}, _second} = frame(second)
  end

  test "the server pings a connected app", %{port: port, pair: pair} do
    configure(ping: 30)
    client = join(port, pair)
    {%{"type" => "ready"}, client} = message(client)
    assert {{:ping, ""}, client} = frame(client)
    assert {{:ping, ""}, _client} = frame(client)
  end

  test "logging the device out closes its app's connection with 4001", %{
    port: port,
    phone: device,
    pair: pair
  } do
    client = join(port, pair)
    {%{"type" => "ready"}, client} = message(client)

    Auth.revoke_device(device.id)

    assert {{:close, 4001, "logged out"}, _client} = frame(client)
    wait_until(fn -> not Phone.connected?(device.id) end)

    # And the key is no use for a new connection.
    client = join(port, pair)
    assert {{:close, 4001, "refused"}, _client} = frame(client)
  end

  test "an app logged out from another device is told so, then and later", %{
    port: port,
    phone: device,
    pair: {public, _private} = pair
  } do
    {:ok, laptop, _token} = Auth.log_in_with_code(Auth.create_login_link().code, "Laptop")
    client = join(port, pair)
    {%{"type" => "ready"}, client} = message(client)

    Auth.revoke_device(device.id, laptop)
    assert {{:close, 4001, "logged out elsewhere"}, _client} = frame(client)

    # A phone that was off at the time hears it when it comes back.
    client = join(port, pair)
    assert {{:close, 4001, "logged out elsewhere"}, _client} = frame(client)

    # One that only knows the key's public half does not.
    {_public, stranger} = key_pair()
    client = join(port, {public, stranger})
    assert {{:close, 4001, "refused"}, _client} = frame(client)
  end

  test "an app that logged itself out is not told that another device did", %{
    port: port,
    phone: device,
    pair: pair
  } do
    client = join(port, pair)
    {%{"type" => "ready"}, client} = message(client)

    Auth.revoke_device(device.id, device)
    assert {{:close, 4001, "logged out"}, _client} = frame(client)

    client = join(port, pair)
    assert {{:close, 4001, "refused"}, _client} = frame(client)
  end

  test "a revoke whose broadcast never arrived is caught by the next check", %{
    port: port,
    phone: device,
    pair: pair
  } do
    configure(recheck: 30)
    client = join(port, pair)
    {%{"type" => "ready"}, client} = message(client)

    # Revoked in the database alone, with no broadcast.
    import Ecto.Query

    Joseph.Repo.update_all(from(d in Auth.Device, where: d.id == ^device.id),
      set: [revoked_at: DateTime.utc_now()]
    )

    assert {{:close, 4001, "logged out"}, _client} = frame(client)
  end

  test "a connection that ends at once is use of the phone", %{
    port: port,
    phone: device,
    pair: pair
  } do
    almost_unused(device)
    {%{"type" => "ready"}, _client} = port |> join(pair) |> message()
    assert just_used?(device)
  end

  test "being connected is use of the phone, and does not bring back one that is logged out", %{
    port: port,
    phone: device,
    pair: pair
  } do
    configure(recheck: 30)
    client = join(port, pair)
    {%{"type" => "ready"}, client} = message(client)

    almost_unused(device)
    wait_until(fn -> just_used?(device) end)

    then = unused(device)
    assert {{:close, 4001, "logged out"}, _client} = frame(client)
    assert last_used(device) == then

    client = join(port, pair)
    assert {{:close, 4001, "refused"}, _client} = frame(client)
    assert last_used(device) == then
  end

  # A stand-in for `Phone.current?/1` that reads the key as usual until
  # the test says the database has gone, and tells the test each time it
  # is asked.
  defp unreadable_on_demand do
    test = self()
    {:ok, gone} = Agent.start_link(fn -> false end)

    read = fn key ->
      send(test, :asked)
      if Agent.get(gone, & &1), do: :unknown, else: Phone.current?(key)
    end

    {read, fn -> Agent.update(gone, fn _ -> true end) end}
  end

  test "a key that cannot be read does not keep a connection open on trust", %{
    port: port,
    phone: device,
    pair: pair
  } do
    {read, go} = unreadable_on_demand()
    configure(recheck: 30, unknown_limit: 3, current: read)

    client = join(port, pair)
    {%{"type" => "ready"}, client} = message(client)

    # Rechecks that read the key leave it open.
    assert_receive :asked
    assert_receive :asked
    assert_receive :asked
    client = say(client, {:ping, "x"})
    assert {{:pong, "x"}, client} = frame(client)

    # Three in a row that cannot, and it closes with a code that says to
    # come back, never with the one that makes the app forget its key.
    go.()
    assert {{:close, 1013, "try again later"}, _client} = frame(client)
    wait_until(fn -> not Phone.connected?(device.id) end)
  end

  test "a change of key while the key cannot be read closes the connection at once", %{
    port: port,
    phone: device,
    pair: pair
  } do
    {read, go} = unreadable_on_demand()
    configure(current: read)

    client = join(port, pair)
    {%{"type" => "ready"}, client} = message(client)
    {pid, _number} = connection(device)

    # The key was replaced, the broadcast arrived, and the database did
    # not answer: the old connection must not stay.
    go.()
    send(pid, {:phone, :key_changed})
    assert {{:close, 1013, "try again later"}, _client} = frame(client)
  end

  test "a key that cannot be read lets nobody in", %{port: port, pair: pair} do
    configure(current: fn _key -> :unknown end)
    client = join(port, pair)
    assert {{:close, 1013, "try again later"}, _client} = frame(client)
  end

  test "forgetting the key closes the connection, and a new key keeps a new one", %{
    port: port,
    phone: device,
    pair: pair
  } do
    client = join(port, pair)
    {%{"type" => "ready"}, client} = message(client)

    # A new key for the same device: the connection made with the old
    # one goes.
    {public, newer} = key_pair()
    {:ok, _key} = Phone.enrol(device, public)
    assert {{:close, 4001, "logged out"}, _client} = frame(client)

    client = join(port, {public, newer})
    {%{"type" => "ready"}, client} = message(client)

    Phone.forget(device)
    assert {{:close, 4001, "logged out"}, _client} = frame(client)
  end

  test "a newer connection of the same app replaces the earlier one", %{
    port: port,
    phone: device,
    pair: pair
  } do
    first = join(port, pair)
    {%{"type" => "ready"}, first} = message(first)

    second = join(port, pair)
    {%{"type" => "ready"}, second} = message(second)

    assert {{:close, 4002, "replaced"}, _first} = frame(first)

    # The newer one is still counted, and still answers.
    wait_until(fn -> length(Registry.lookup(Joseph.Phone.Registry, device.id)) == 1 end)
    assert Phone.connected?(device.id)
    second = say(second, {:ping, "x"})
    assert {{:pong, "x"}, _second} = frame(second)
  end

  test "of two connections that open at once, the one with the higher number stays", %{
    port: port,
    phone: device,
    pair: pair
  } do
    client = join(port, pair)
    {%{"type" => "ready"}, client} = message(client)
    {pid, number} = connection(device)

    # What the other of a pair that opened together would say: it has the
    # lower number, so this one stays. Without the numbers each would
    # close the other.
    send(pid, {:phone, :replaced, number - 1})
    client = say(client, {:ping, "x"})
    assert {{:pong, "x"}, client} = frame(client)

    send(pid, {:phone, :replaced, number + 1})
    assert {{:close, 4002, "replaced"}, _client} = frame(client)
  end

  describe "notifications" do
    alias Joseph.Phone.Outbox

    defp note(tag \\ "message-s-1") do
      %{title: "Joseph", body: "Done.", url: "/", tag: tag, category: "message"}
    end

    test "one that waited is handed over when the app connects, and one that comes is sent at once",
         %{port: port, phone: device, pair: pair} do
      assert Outbox.notify(note("message-s-1")) == 1

      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)

      assert {%{
                "type" => "notify",
                "id" => first,
                "tag" => "message-s-1",
                "category" => "message",
                "title" => "Joseph",
                "body" => "Done.",
                "url" => "/"
              }, client} = message(client)

      assert Outbox.notify(note("message-s-2")) == 1

      assert {%{"type" => "notify", "id" => second, "tag" => "message-s-2"}, client} =
               message(client)

      assert second > first

      # Acknowledged, they are not kept waiting.
      client = tell(client, %{type: "ack", id: first})
      client = tell(client, %{type: "ack", id: second})
      client = say(client, {:ping, "x"})
      assert {{:pong, "x"}, _client} = frame(client)
      assert Outbox.pending(device.id) == []
    end

    test "one that was not acknowledged is sent again on the next connection, and not twice on one",
         %{port: port, phone: device, pair: pair} do
      Outbox.notify(note())

      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)
      {%{"type" => "notify", "id" => id}, client} = message(client)

      # Something else arriving does not send the first again.
      Outbox.notify(note("message-s-2"))
      {%{"type" => "notify", "tag" => "message-s-2"}, client} = message(client)
      say(client, {:close, 1000, ""})
      wait_until(fn -> not Phone.connected?(device.id) end)

      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)
      assert {%{"type" => "notify", "id" => ^id}, client} = message(client)
      assert {%{"type" => "notify", "tag" => "message-s-2"}, _client} = message(client)
    end

    test "one that is taken back is cleared on the phone, or never sent", %{
      port: port,
      phone: device,
      pair: pair
    } do
      # Withdrawn before the app connected: it never arrives.
      Outbox.notify(note("permission-s-7"))
      Outbox.withdraw({:tag, "permission-s-7"})

      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)

      Outbox.notify(note("message-s-1"))
      {%{"type" => "notify", "id" => id, "tag" => "message-s-1"}, client} = message(client)
      client = tell(client, %{type: "ack", id: id})

      assert Outbox.withdraw({:category, "message"}) == 1

      assert {%{"type" => "dismiss", "id" => dismissal, "category" => "message"}, client} =
               message(client)

      client = tell(client, %{type: "ack", id: dismissal})
      client = say(client, {:ping, "x"})
      assert {{:pong, "x"}, _client} = frame(client)
      assert Outbox.pending(device.id) == []
    end

    test "an app cannot acknowledge what it was not sent", %{
      port: port,
      phone: device,
      pair: pair
    } do
      other = device("Another phone")
      {public, _private} = key_pair()
      {:ok, _} = Phone.enrol(other, public)
      Outbox.notify(note())
      [%{id: theirs}] = Outbox.pending(other.id)
      [%{id: mine}] = Outbox.pending(device.id)

      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)
      {%{"type" => "notify", "id" => ^mine}, client} = message(client)

      client = tell(client, %{type: "ack", id: theirs})
      client = tell(client, %{type: "ack", id: "#{mine}"})
      client = tell(client, %{type: "ack"})
      client = say(client, {:ping, "x"})
      assert {{:pong, "x"}, _client} = frame(client)

      assert [%{id: ^theirs}] = Outbox.pending(other.id)
      assert [%{id: ^mine}] = Outbox.pending(device.id)
    end

    test "a connection whose key has just been replaced is handed nothing meant for the new one",
         %{port: port, phone: device, pair: pair} do
      import Ecto.Query

      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)

      # The key is replaced in the database, and the old connection has
      # not heard of it yet: the moment between the two.
      {public, _private} = key_pair()

      Joseph.Repo.update_all(from(k in Phone.Key, where: k.device_id == ^device.id),
        set: [public_key: public]
      )

      assert Outbox.notify(note()) == 1
      client = say(client, {:ping, "x"})
      assert {{:pong, "x"}, _client} = frame(client)
      assert [%{type: "notify"}] = Outbox.pending(device.id)
      assert [%Phone.Notice{sent_at: nil}] = Joseph.Repo.all(Phone.Notice)
    end

    test "one the app says it could not show leaves nothing to take back", %{
      port: port,
      pair: pair
    } do
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)

      Outbox.notify(note())
      {%{"type" => "notify", "id" => id}, client} = message(client)
      client = tell(client, %{type: "ack", id: id, shown: false})
      client = say(client, {:ping, "x"})
      assert {{:pong, "x"}, _client} = frame(client)

      assert Joseph.Repo.all(Phone.Notice) == []
      assert Outbox.withdraw({:category, "message"}) == 0
    end

    test "turning notifications off has the app clear what it was sent", %{
      port: port,
      phone: device,
      pair: pair
    } do
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)

      Outbox.notify(note())
      {%{"type" => "notify", "id" => id}, client} = message(client)
      client = tell(client, %{type: "ack", id: id})

      :ok = Phone.set_notifications(device, false)
      assert {%{"type" => "dismiss", "id" => dismissal, "all" => true}, client} = message(client)
      client = tell(client, %{type: "ack", id: dismissal})
      client = say(client, {:ping, "x"})
      assert {{:pong, "x"}, _client} = frame(client)
      assert Joseph.Repo.all(Phone.Notice) == []
    end

    test "an app whose notifications are off is sent none", %{
      port: port,
      phone: device,
      pair: pair
    } do
      :ok = Phone.set_notifications(device, false)
      assert Outbox.notify(note()) == 0

      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)
      client = say(client, {:ping, "x"})
      assert {{:pong, "x"}, _client} = frame(client)
    end
  end

  describe "the screen lock" do
    test "the app's unlock key and what it says of the lock are kept", %{
      port: port,
      phone: device,
      pair: pair
    } do
      {unlock, _private} = key_pair()
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)

      client = tell(client, %{type: "lock", key: unlock, secure: true})
      wait_until(fn -> match?(%{unlock: true, lock_secure: true}, Phone.status(device.id)) end)
      assert {:ok, ^unlock} = Phone.unlock_key(device.id)

      # A later word with no key changes the lock and leaves the key.
      tell(client, %{type: "lock", secure: false})
      wait_until(fn -> match?(%{unlock: true, lock_secure: false}, Phone.status(device.id)) end)
    end

    test "changes that come fast are recorded once, as the app last said", %{
      port: port,
      phone: device,
      pair: pair
    } do
      configure(lock_every: 300)
      [{first, _}, {second, _}, {last, _}] = for _ <- 1..3, do: key_pair()
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)
      Phone.subscribe()
      id = device.id

      client = tell(client, %{type: "lock", key: first, secure: true})
      assert_receive {:phone_changed, ^id}, 1_000

      client =
        Enum.reduce(1..20, client, fn _n, client ->
          client = tell(client, %{type: "lock", key: second, secure: true})
          tell(client, %{type: "lock", key: first, secure: true})
        end)

      tell(client, %{type: "lock", key: last, secure: false})

      assert_receive {:phone_changed, ^id}, 1_000
      assert {:ok, ^last} = Phone.unlock_key(id)
      assert Phone.status(id).lock_secure == false
      refute_receive {:phone_changed, ^id}, 400
    end

    test "a key that is none, or the connection's own, is not taken, and the key is not logged",
         %{port: port, phone: device, pair: {public, _private} = pair} do
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)

      log =
        capture_log(fn ->
          client = tell(client, %{type: "lock", key: "bm90IGEga2V5", secure: true})
          client = tell(client, %{type: "lock", key: public, secure: true})
          # The connection goes on.
          tell(client, %{type: "adb", port: nil})
          wait_until(fn -> match?(%{adb: %{port: nil}}, Phone.status(device.id)) end)
        end)

      # The app has still not said how its lock stands.
      assert {:error, :unsaid} = Phone.unlock_key(device.id)
      assert log =~ "the unlock key of device #{device.id} was not taken (invalid_key)"
      refute log =~ "bm90IGEga2V5"
      refute log =~ public
    end
  end

  describe "the adb address" do
    alias Joseph.Phone.Adb

    test "the app's report is kept, and one that points outside the tailnet is not", %{
      port: port,
      phone: device,
      pair: pair
    } do
      configure(adb_every: 0)
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)

      client = tell(client, %{type: "adb", address: "100.99.0.5", port: 38_605, kind: "tls"})
      wait_until(fn -> match?(%{adb: %{port: 38_605}}, Phone.status(device.id)) end)

      # Dropped without a word to the app, and with one in the log that
      # names the device and not the address. The connection goes on.
      log =
        capture_log(fn ->
          client = tell(client, %{type: "adb", address: "192.0.2.42", port: 5555, kind: "tcp"})
          client = tell(client, %{type: "adb", address: "100.99.0.3", port: 5555, kind: "tcp"})
          client = tell(client, %{type: "adb"})
          client = say(client, {:ping, "x"})
          assert {{:pong, "x"}, _client} = frame(client)
        end)

      assert log =~ "was not taken from device #{device.id}"
      assert log =~ "the address is not the phone's"
      refute log =~ "192.0.2.42"
      refute log =~ "100.99.0.3"
      assert %{adb: %{address: "100.99.0.5", port: 38_605}} = Phone.status(device.id)

      tell(client, %{type: "adb", port: nil})
      wait_until(fn -> match?(%{adb: %{port: nil}}, Phone.status(device.id)) end)
    end

    test "reports that come faster than a phone makes them are passed over", %{
      port: port,
      phone: device,
      pair: pair
    } do
      configure(adb_every: 60_000)
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)

      client = tell(client, %{type: "adb", address: "100.99.0.5", port: 38_605, kind: "tls"})
      wait_until(fn -> match?(%{adb: %{port: 38_605}}, Phone.status(device.id)) end)

      client =
        Enum.reduce(1..50, client, fn n, client ->
          tell(client, %{type: "adb", address: "100.99.0.5", port: 40_000 + n, kind: "tls"})
        end)

      client = say(client, {:ping, "x"})
      assert {{:pong, "x"}, _client} = frame(client)
      assert %{adb: %{port: 38_605}} = Phone.status(device.id)
    end

    test "the server asks a connected app, and gives what it answers", %{
      port: port,
      phone: device,
      pair: pair
    } do
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)
      :ok = Adb.report(device.id, %{"address" => "100.99.0.5", "port" => 38_605, "kind" => "tls"})

      # Old enough to be asked for again.
      import Ecto.Query

      Joseph.Repo.update_all(from(k in Phone.Key, where: k.device_id == ^device.id),
        set: [adb_at: DateTime.add(DateTime.utc_now(), -60)]
      )

      asking = Task.async(fn -> Adb.current() end)
      assert {%{"type" => "ask", "what" => "adb"}, client} = message(client)
      tell(client, %{type: "adb", address: "100.99.0.5", port: 41_233, kind: "tls"})

      assert {:ok, %{port: 41_233, fresh: true, connected: true}} = Task.await(asking)
    end
  end

  describe "where the phone is" do
    alias Joseph.Phone.Location

    test "for a weather question the app is asked about where it is", %{
      port: port,
      phone: device,
      pair: pair
    } do
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)
      client = tell(client, %{type: "state", location: true})
      wait_until(fn -> Phone.status(device.id).location end)

      asking = Task.async(fn -> Location.nearby(device.id) end)
      assert {%{"type" => "ask", "what" => "weather", "id" => id}, client} = message(client)

      tell(client, %{
        type: "location",
        id: id,
        latitude: 51.51,
        longitude: -0.13,
        time: System.system_time(:millisecond)
      })

      assert {:ok, %{latitude: 51.51, longitude: -0.13}} = Task.await(asking)
    end

    test "the app says whether Joseph may ask, and answers when it is asked", %{
      port: port,
      phone: device,
      pair: pair
    } do
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)
      assert Phone.status(device.id).location == false
      assert Location.fix() == {:error, :off}

      client = tell(client, %{type: "state", location: true})
      wait_until(fn -> Phone.status(device.id).location end)

      asking = Task.async(fn -> Location.fix() end)
      assert {%{"type" => "ask", "what" => "location", "id" => id}, client} = message(client)

      client =
        tell(client, %{
          type: "location",
          id: id,
          latitude: 51.5074,
          longitude: -0.1278,
          accuracy: 12.5,
          time: 1_797_300_000_000,
          provider: "fused"
        })

      assert {:ok, %{latitude: 51.5074, longitude: -0.1278, accuracy: 12.5}} = Task.await(asking)

      # Turned off on the phone, the server is told and asks no more.
      tell(client, %{type: "state", location: false})
      wait_until(fn -> not Phone.status(device.id).location end)
      assert Location.fix() == {:error, :off}
    end

    test "turned off on the phone while a request waits, the request ends and a fix is not passed on",
         %{port: port, phone: device, pair: pair} do
      configure(location_every: 0)
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)
      client = tell(client, %{type: "state", location: true})
      wait_until(fn -> Phone.status(device.id).location end)

      asking = Task.async(fn -> Location.fix() end)
      assert {%{"type" => "ask", "what" => "location", "id" => id}, client} = message(client)

      # The switch goes off, and the fix that was being found comes after.
      client = tell(client, %{type: "state", location: false})
      assert Task.await(asking) == {:error, {:phone, "off"}}

      Phoenix.PubSub.subscribe(Joseph.PubSub, Location.topic(device.id))
      client = tell(client, %{type: "location", id: id, latitude: 51.5074, longitude: -0.1278})
      assert_receive {:phone_location, ^id, {:error, "off"}}
      client = say(client, {:ping, "x"})
      assert {{:pong, "x"}, _client} = frame(client)
    end

    test "a phone that answers it has no fix says why", %{port: port, pair: pair} do
      client = join(port, pair)
      {%{"type" => "ready"}, client} = message(client)
      client = tell(client, %{type: "state", location: true})
      client = say(client, {:ping, "x"})
      {{:pong, "x"}, client} = frame(client)

      asking = Task.async(fn -> Location.fix() end)
      {%{"type" => "ask", "id" => id}, client} = message(client)
      tell(client, %{type: "location", id: id, error: "disabled"})

      assert Task.await(asking) == {:error, {:phone, "disabled"}}
    end
  end

  test "another device's app is left alone by all of this", %{
    port: port,
    phone: device,
    pair: pair
  } do
    other = device("Another phone")
    {public, other_private} = key_pair()
    {:ok, _} = Phone.enrol(other, public)

    client = join(port, {public, other_private})
    other_id = other.id
    {%{"type" => "ready", "device" => ^other_id}, client} = message(client)

    mine = join(port, pair)
    {%{"type" => "ready"}, _mine} = message(mine)
    Auth.revoke_device(device.id)
    Phone.forget(device)

    client = say(client, {:ping, "x"})
    assert {{:pong, "x"}, _client} = frame(client)
    assert Phone.connected?(other.id)
  end
end
