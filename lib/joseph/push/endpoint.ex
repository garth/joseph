defmodule Joseph.Push.Endpoint do
  @moduledoc """
  Whether the server may post to the address a push subscription gives.

  A browser hands over the address of its maker's push service, but a
  logged-in page can hand over any address, and the server is often on
  networks the page is not: its own machine, the network at home, a
  tailnet. So the address has to be one a public push service can have.
  The makers' services are not listed here, since they change their hosts
  and a browser can be set to use another.

  `well_formed?/1` is asked when a subscription is recorded and looks at
  the address alone. `check/1` is asked before each send and also looks
  the host up, since a public name can point to a private address and can
  be changed to later. It gives the address it approved, and the send
  connects to that one and is not looked up again, so a name that changes
  in between cannot take the connection elsewhere. The name is still the
  one TLS checks the certificate against and the request is addressed to.
  Redirects are not followed (`Joseph.Push`).
  """

  # The endings of names that no public push service has.
  @private_names ~w(localhost local internal intranet lan home private corp arpa test invalid ts.net)

  # {network, prefix length}: the blocks IANA's registry of special
  # addresses marks as not reachable from the internet, and the
  # multicast, reserved and broadcast ones.
  @private_v4 [
    {{0, 0, 0, 0}, 8},
    {{10, 0, 0, 0}, 8},
    # Shared address space, which a tailnet uses.
    {{100, 64, 0, 0}, 10},
    {{127, 0, 0, 0}, 8},
    {{169, 254, 0, 0}, 16},
    {{172, 16, 0, 0}, 12},
    {{192, 0, 0, 0}, 24},
    # For documentation, three of them.
    {{192, 0, 2, 0}, 24},
    {{198, 51, 100, 0}, 24},
    {{203, 0, 113, 0}, 24},
    # The relays of 6to4, given up.
    {{192, 88, 99, 0}, 24},
    {{192, 168, 0, 0}, 16},
    {{198, 18, 0, 0}, 15},
    # Multicast, reserved and broadcast.
    {{224, 0, 0, 0}, 3}
  ]

  @doc """
  Whether `endpoint` is an HTTPS address on the usual port, with a host
  that is a full public name and no user in it.
  """
  def well_formed?(endpoint) when is_binary(endpoint) do
    case URI.new(endpoint) do
      {:ok, %URI{scheme: "https", host: host, port: 443, userinfo: nil}} when is_binary(host) ->
        public_name?(String.downcase(host))

      _ ->
        false
    end
  end

  def well_formed?(_endpoint), do: false

  # The last part begins with a letter, which no form of an IP address
  # does, the short and hexadecimal ones a resolver takes among them.
  defp public_name?(host) do
    host =~ ~r/\A([a-z0-9]([a-z0-9_-]*[a-z0-9])?\.)+[a-z][a-z0-9-]*\z/ and
      not Enum.any?(@private_names, &String.ends_with?(host, "." <> &1))
  end

  @doc """
  Whether the server may post to `endpoint` now: `{:ok, address}`, with
  the IP address to connect to, or an error that says whether another try
  can help. `{:error, :not_public}` is final: the
  address itself is not one a public push service can have. The others can
  pass: `{:error, :private_address}` when the host's name led to an
  address that is not public, which a DNS blocker or a captive portal
  makes any name do for a while, and `{:error, reason}` when the host
  could not be looked up.
  """
  def check(endpoint) do
    if well_formed?(endpoint) do
      with {:ok, addresses} <- resolver().(URI.parse(endpoint).host) do
        if addresses != [] and Enum.all?(addresses, &public?/1),
          do: {:ok, hd(addresses)},
          else: {:error, :private_address}
      end
    else
      {:error, :not_public}
    end
  end

  # What looks a host up, which the tests replace.
  defp resolver, do: Application.get_env(:joseph, :push_resolver, &resolve/1)

  # Every address of the host, IPv4 first. One family is enough: most
  # hosts here have no IPv6.
  defp resolve(host) do
    host = String.to_charlist(host)

    case {:inet.getaddrs(host, :inet, 5_000), :inet.getaddrs(host, :inet6, 5_000)} do
      {{:error, reason}, {:error, _}} -> {:error, reason}
      {v4, v6} -> {:ok, found(v4) ++ found(v6)}
    end
  end

  defp found({:ok, addresses}), do: addresses
  defp found({:error, _}), do: []

  @doc "Whether an IP address is one on the public internet."
  def public?({_, _, _, _} = address) do
    bits = bits(address)

    not Enum.any?(@private_v4, fn {network, length} ->
      Bitwise.bsr(bits, 32 - length) == Bitwise.bsr(bits(network), 32 - length)
    end)
  end

  # An IPv4 address written as an IPv6 one, plain or for a translator.
  def public?({0, 0, 0, 0, 0, 0xFFFF, high, low}), do: public?(v4(high, low))
  def public?({0x64, 0xFF9B, 0, 0, 0, 0, high, low}), do: public?(v4(high, low))

  # The addresses in use on the internet are 2000::/3. 2002::/16 (6to4)
  # holds an IPv4 address. Within 2000::/3, 2001::/23 is for protocols,
  # Teredo (2001::/32) and benchmarking among them, and 2001:db8::/32 and
  # 3fff::/20 are for documentation.
  def public?({0x2002, high, low, _, _, _, _, _}), do: public?(v4(high, low))
  def public?({0x2001, second, _, _, _, _, _, _}) when second < 0x200, do: false
  def public?({0x2001, 0xDB8, _, _, _, _, _, _}), do: false
  def public?({0x3FFF, second, _, _, _, _, _, _}) when second < 0x1000, do: false
  def public?({first, _, _, _, _, _, _, _}), do: first in 0x2000..0x3FFF

  defp bits({a, b, c, d}) do
    <<bits::32>> = <<a, b, c, d>>
    bits
  end

  defp v4(high, low) do
    <<a, b, c, d>> = <<high::16, low::16>>
    {a, b, c, d}
  end
end
