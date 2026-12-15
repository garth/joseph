defmodule Joseph.Phone.Tailnet do
  @moduledoc """
  Which address on the tailnet is the phone's, as the server finds out
  for itself.

  The Android app says where adb is reached on the phone
  (`Joseph.Phone.Adb`), and what it says is the word of a logged-in
  session, not provably the phone's. An address inside the tailnet's
  range is not enough: the server's own address is in it, and every
  other node's. So the server takes an address only when it is the
  phone's by its own knowledge, one of two ways:

    * `config :joseph, :phone, addresses:` (`JOSEPH_PHONE_ADDRESSES`)
      lists the phone's addresses, and nothing else is taken;
    * failing that, the tailnet's own list of nodes says so:
      `tailscale status --json` (`JOSEPH_TAILSCALE` names the program),
      in which the address has to belong to a node other than this
      machine whose system is Android.

  When neither can be had, as when the `tailscale` program is not there
  or does not answer, no address is taken (`{:error, :unchecked}`).
  """

  require Logger

  @timeout 5_000

  @doc """
  Whether `ip`, an address as `:inet` parses one, is the phone's.
  Returns `{:ok, name}` with the node's name, `{:error, :not_the_phone}`,
  or `{:error, :unchecked}` when the server could not find out.
  """
  def phone(ip) when is_tuple(ip) do
    case configured() do
      [] ->
        case nodes() do
          {:ok, nodes} ->
            case Enum.find(nodes, &(android?(&1) and ip in &1.addresses)) do
              nil -> {:error, :not_the_phone}
              node -> {:ok, node.name}
            end

          :error ->
            {:error, :unchecked}
        end

      addresses ->
        if ip in addresses, do: {:ok, "the phone"}, else: {:error, :not_the_phone}
    end
  end

  defp android?(node), do: String.downcase(to_string(node.os)) == "android"

  # The addresses the configuration says are the phone's, parsed. One
  # that is no address is left out, so it matches nothing.
  defp configured do
    for address <- List.wrap(Application.get_env(:joseph, :phone, [])[:addresses]),
        {:ok, ip} <- [parse(address)],
        do: ip
  end

  @doc """
  The tailnet's other nodes, each with its `:name`, its `:os` and its
  `:addresses`, parsed: `{:ok, nodes}`, or `:error` when the list cannot
  be had. This machine itself is not among them.
  """
  def nodes do
    case Application.get_env(:joseph, :tailnet_nodes) do
      nil -> asked()
      fun when is_function(fun, 0) -> fun.()
      nodes when is_list(nodes) -> {:ok, Enum.map(nodes, &tidy/1)}
    end
  end

  defp asked do
    program = Application.get_env(:joseph, :phone, [])[:tailscale] || "tailscale"

    case Joseph.Command.run(program, ["status", "--json"],
           timeout: @timeout,
           stderr_to_stdout: false
         ) do
      {output, 0} ->
        read(output)

      _ ->
        Logger.warning("The tailnet's nodes could not be listed, so no adb address is taken")
        :error
    end
  rescue
    # The program is not there.
    _ ->
      Logger.warning("The tailnet's nodes could not be listed, so no adb address is taken")
      :error
  end

  @doc """
  Reads what `tailscale status --json` printed: `{:ok, nodes}` of its
  peers, or `:error` when it is not that.
  """
  def read(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"Peer" => peers}} when is_map(peers) ->
        {:ok,
         for {_key, %{} = peer} <- peers do
           tidy(%{
             name: peer["HostName"],
             os: peer["OS"],
             addresses: List.wrap(peer["TailscaleIPs"])
           })
         end}

      # A node with no peers has none listed.
      {:ok, %{"Self" => _self}} ->
        {:ok, []}

      _ ->
        :error
    end
  end

  defp tidy(node) do
    addresses =
      for address <- List.wrap(node[:addresses] || node["addresses"]),
          {:ok, ip} <- [parse(address)],
          do: ip

    %{
      name: to_string(node[:name] || node["name"] || "a node with no name"),
      os: to_string(node[:os] || node["os"] || ""),
      addresses: addresses
    }
  end

  @doc """
  Reads an address as written plainly: `{:ok, ip}` or `:error`. Leading
  zeros, octal, hexadecimal, a zone after `%` and anything around it are
  no address here.
  """
  def parse(address) when is_binary(address) do
    case :inet.parse_strict_address(String.to_charlist(address)) do
      {:ok, ip} -> if plain?(address), do: {:ok, ip}, else: :error
      {:error, _} -> :error
    end
  rescue
    _ -> :error
  end

  def parse(_address), do: :error

  # Digits, dots, colons and hexadecimal letters only, and for IPv4 no
  # part written with a leading zero.
  defp plain?(address) do
    String.match?(address, ~r/\A[0-9A-Fa-f:.]+\z/) and
      not String.match?(address, ~r/(\A|\.)0[0-9]/)
  end
end
