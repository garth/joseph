defmodule Joseph.QuickAnswers.FetchTest do
  use ExUnit.Case, async: true

  alias Joseph.QuickAnswers.Fetch

  defp fetch(reply) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, {:asked, conn})
      reply.(conn)
    end)

    Fetch.json(url: "http://service.test/", plug: {Req.Test, __MODULE__})
  end

  test "gives the status and the decoded reply" do
    assert fetch(&Req.Test.json(&1, %{"a" => 1})) == {:ok, 200, %{"a" => 1}}
    assert fetch(&Plug.Conn.send_resp(&1, 500, "")) == {:ok, 500, nil}
    assert fetch(&Plug.Conn.send_resp(&1, 200, "not JSON")) == {:ok, 200, nil}
  end

  test "drops a reply over the limit" do
    fits = JSON.encode!(String.duplicate("a", Fetch.most_bytes() - 2))
    assert {:ok, 200, "aaa" <> _} = fetch(&Plug.Conn.send_resp(&1, 200, fits))
    assert fetch(&Plug.Conn.send_resp(&1, 200, fits <> " ")) == {:ok, 200, nil}
  end

  test "asks for no compression, which could hide a long reply" do
    fetch(&Req.Test.json(&1, %{}))
    assert_receive {:asked, conn}
    assert Plug.Conn.get_req_header(conn, "accept-encoding") == []
  end

  test "asks once, and follows no redirect" do
    assert {:ok, 302, nil} = fetch(&Req.Test.redirect(&1, to: "/elsewhere"))
    assert {:ok, 503, nil} = fetch(&Plug.Conn.send_resp(&1, 503, ""))
    assert_receive {:asked, _conn}
    assert_receive {:asked, _conn}
    refute_receive {:asked, _conn}, 50
  end

  test "says whether it was slow or down" do
    assert fetch(&Req.Test.transport_error(&1, :timeout)) == {:error, :timeout}
    assert fetch(&Req.Test.transport_error(&1, :econnrefused)) == {:error, :down}
  end
end
