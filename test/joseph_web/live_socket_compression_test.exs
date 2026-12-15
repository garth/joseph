defmodule JosephWeb.LiveSocketCompressionTest do
  @moduledoc """
  The pages' websocket offers compression, over real sockets: the endpoint
  is served on a port of this test's own and a websocket client asks for
  permessage-deflate, as every browser does.
  """

  use ExUnit.Case, async: true

  setup do
    server =
      start_supervised!(
        Supervisor.child_spec(
          {Bandit, plug: JosephWeb.Endpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false},
          id: :compression_endpoint
        )
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    %{port: port}
  end

  # The extensions the server agrees to when a client asks for compression.
  defp extensions(port, path) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, mode: :passive, protocols: [:http1])

    {:ok, conn, ref} =
      Mint.WebSocket.upgrade(:ws, conn, path, [], extensions: [Mint.WebSocket.PerMessageDeflate])

    {status, headers} = answer(conn, ref, {nil, nil})
    Mint.HTTP.close(conn)
    assert status == 101
    for {"sec-websocket-extensions", value} <- headers, do: value
  end

  defp answer(_conn, _ref, {status, headers}) when status != nil and headers != nil,
    do: {status, headers}

  defp answer(conn, ref, acc) do
    {:ok, conn, responses} = Mint.WebSocket.recv(conn, 0, 5_000)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, status}, {_, headers} -> {status, headers}
        {:headers, ^ref, headers}, {status, _} -> {status, headers}
        _other, acc -> acc
      end)

    answer(conn, ref, acc)
  end

  test "the pages' socket compresses", %{port: port} do
    assert [extension] = extensions(port, "/live/websocket?vsn=2.0.0")
    assert extension =~ "permessage-deflate"
  end

  test "the terminal's and the dictation's socket does not", %{port: port} do
    assert extensions(port, "/socket/websocket?vsn=2.0.0") == []
  end
end
