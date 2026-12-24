defmodule Joseph.Push.EndpointTest do
  use ExUnit.Case, async: true

  alias Joseph.Push.Endpoint

  test "private, shared and reserved addresses are not public" do
    for address <- ~w(0.0.0.0 10.1.2.3 100.64.0.1 100.127.255.255 127.0.0.1 169.254.169.254
              172.16.0.1 172.31.255.255 192.0.0.8 192.168.0.1 198.18.0.1 198.19.255.255
              224.0.0.1 240.0.0.1 255.255.255.255 192.0.2.1 198.51.100.7 203.0.113.9
              192.88.99.1
              :: ::1 ::7f00:1 ::ffff:127.0.0.1 ::ffff:192.168.0.1 64:ff9b::10.0.0.1
              2002:7f00:1:: 2001:0:4136:e378::1 fc00::1 fd7a:115c:a1e0::1 fe80::1 fec0::1
              ff02::1 2001:db8::1 2001:db8:ffff::1 2001:2::1 2001:10::1 2001:1ff::1 3fff::1
              3fff:fff::1) do
      assert {address, false} == {address, Endpoint.public?(ip(address))}
    end
  end

  test "the internet's addresses are public" do
    for address <- ~w(1.1.1.1 9.255.255.255 11.0.0.0 100.63.255.255 100.128.0.0 172.15.255.255
              172.32.0.0 192.167.255.255 192.169.0.0 198.17.255.255 198.20.0.0 223.255.255.255
              ::ffff:1.1.1.1 64:ff9b::1.1.1.1 2002:101:101:: 2606:4700::1111 2a00:1450:4001::a
              192.0.3.0 198.51.101.0 203.0.114.0 192.88.100.0 2001:200::1 2001:db9::1
              3fff:1000::1) do
      assert {address, true} == {address, Endpoint.public?(ip(address))}
    end
  end

  test "a host is allowed only when every address it has is public" do
    assert {:ok, {93, 184, 216, 34}} = Endpoint.check("https://push.example/x")
    assert {:error, :private_address} = Endpoint.check("https://inside.example/x")
    assert {:error, :nxdomain} = Endpoint.check("https://unknown.example/x")
    assert {:error, :not_public} = Endpoint.check("https://10.0.0.1/x")
  end

  defp ip(text) do
    {:ok, address} = text |> String.to_charlist() |> :inet.parse_address()
    address
  end
end
