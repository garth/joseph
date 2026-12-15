defmodule Joseph.Phone.Adb do
  @moduledoc """
  Where adb is reached on the phone, so that `adb connect` needs nobody
  to look the address up (issue #55).

  Android's Wireless debugging listens on a port that changes each time
  it is switched on, and the phone's address can change too. The app
  finds both on the phone and reports them over its own connection
  (`JosephWeb.AppSocket`): when it connects, when the network changes,
  when the phone is unlocked, and when the server asks. The latest report
  is kept on the app's row. `joseph phone adb-connect` reads it
  (`current/1`) and runs `adb connect` itself. The server connects to
  nothing by itself.

  A report is the word of whoever holds the connection, which is a
  logged-in session and not provably the phone (`Joseph.Phone`). So it is
  taken only when the address is inside the tailnet's range
  (`config :joseph, :phone, tailnet:`) and the port is from 1024 up: a
  report can never point `adb` at a host outside the tailnet. Pairing,
  which makes the phone trust this server's adb key, is done once by
  hand and is no part of this.
  """

  import Ecto.Query

  alias Joseph.Auth.Device
  alias Joseph.Phone
  alias Joseph.Phone.Key
  alias Joseph.Repo

  @pubsub Joseph.PubSub

  # The ranges Tailscale and Headscale give addresses from.
  @tailnet ["100.64.0.0/10", "fd7a:115c:a1e0::/48"]
  @kinds ["tls", "tcp"]
  @ask_timeout 5_000

  @doc """
  Records what the app on `device_id` says: a map with `"address"`,
  `"port"` and `"kind"` (`"tls"` for Wireless debugging, `"tcp"` for a
  fixed port), or one with no port when the phone found no adb listening.

  Returns `:ok`, or `{:error, :invalid}` for an address outside the
  tailnet, a port below 1024 or anything else that is not such a report,
  in which case what was recorded before stays.
  """
  def report(device_id, %{"port" => nil}), do: store(device_id, nil, nil, nil)

  def report(device_id, %{"address" => address, "port" => port, "kind" => kind})
      when is_binary(address) and is_integer(port) and kind in @kinds do
    if port in 1024..65_535 and tailnet?(address),
      do: store(device_id, address, port, kind),
      else: {:error, :invalid}
  end

  def report(_device_id, _report), do: {:error, :invalid}

  defp store(device_id, address, port, kind) do
    now = DateTime.utc_now()

    Repo.update_all(from(k in Key, where: k.device_id == ^device_id),
      set: [adb_address: address, adb_port: port, adb_kind: kind, adb_at: now]
    )

    Phoenix.PubSub.broadcast(@pubsub, topic(device_id), {:phone_adb, device_id})
    Phoenix.PubSub.broadcast(@pubsub, Phone.topic(), {:phone_changed, device_id})
    :ok
  end

  @doc "Whether `address` is an IP address inside the tailnet's range."
  def tailnet?(address) when is_binary(address) do
    case :inet.parse_strict_address(String.to_charlist(address)) do
      {:ok, ip} -> Enum.any?(ranges(), &within?(ip, &1))
      {:error, _} -> false
    end
  end

  def tailnet?(_address), do: false

  defp ranges do
    (Application.get_env(:joseph, :phone, [])[:tailnet] || @tailnet)
    |> Enum.flat_map(fn range ->
      with [base, bits] <- String.split(range, "/"),
           {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(base)),
           {bits, ""} <- Integer.parse(bits) do
        [{ip, bits}]
      else
        _ -> []
      end
    end)
  end

  # Whether `ip` and the range's base agree in the range's leading bits.
  defp within?(ip, {base, bits}) when tuple_size(ip) == tuple_size(base) do
    size = if tuple_size(ip) == 4, do: 8, else: 16
    total = size * tuple_size(ip)

    if bits in 0..total do
      <<a::size(^bits), _::bitstring>> = bytes(ip, size)
      <<b::size(^bits), _::bitstring>> = bytes(base, size)
      a == b
    else
      false
    end
  end

  defp within?(_ip, _range), do: false

  defp bytes(ip, size), do: for(part <- Tuple.to_list(ip), into: <<>>, do: <<part::size(size)>>)

  @doc """
  Where adb is reached on the phone now.

  The phone is the one whose app reported last, or the one that is
  connected when none has. If its app is connected it is asked again
  first and given `opts[:timeout]` ms (five seconds) to answer, so the
  answer is as the phone stands now. Otherwise, or if it does not answer
  in time, the last report is given, with its time.

  Returns `{:ok, info}` with `:address`, `:port`, `:kind`, `:at` (when
  the phone said so), `:fresh` (whether it said so just now), `:connected`
  and `:device` (the device's name), or:

    * `{:error, :no_phone}` when no app is enrolled;
    * `{:error, {:no_adb, info}}` when the phone's last word is that it
      found no adb listening, or it has said nothing yet.
  """
  def current(opts \\ []) do
    case phone() do
      nil ->
        {:error, :no_phone}

      {key, device} ->
        connected? = Phone.connected?(key.device_id)
        fresh? = connected? and ask(key.device_id, opts[:timeout] || @ask_timeout) == :ok
        key = if fresh?, do: Repo.get!(Key, key.id), else: key

        info = %{
          address: key.adb_address,
          port: key.adb_port,
          kind: key.adb_kind,
          at: key.adb_at,
          fresh: fresh?,
          connected: connected?,
          device: device.name
        }

        if key.adb_port, do: {:ok, info}, else: {:error, {:no_adb, info}}
    end
  end

  # The app that reported adb last, or failing that the one that
  # connected last, among the devices that can still log in.
  defp phone do
    Repo.one(
      from k in Key,
        join: d in Device,
        on: d.id == k.device_id,
        where: is_nil(d.revoked_at),
        order_by: [
          desc_nulls_last: k.adb_at,
          desc_nulls_last: k.connected_at,
          desc: k.inserted_at
        ],
        limit: 1,
        select: {k, d}
    )
  end

  # Asks the app for a report and waits for it.
  defp ask(device_id, timeout) do
    Phoenix.PubSub.subscribe(@pubsub, topic(device_id))
    Phoenix.PubSub.broadcast(@pubsub, Phone.device_topic(device_id), {:phone, :ask, "adb"})

    receive do
      {:phone_adb, ^device_id} -> :ok
    after
      timeout -> :timeout
    end
  after
    Phoenix.PubSub.unsubscribe(@pubsub, topic(device_id))
  end

  @doc "The topic that says the app on `device_id` has reported (`{:phone_adb, device_id}`)."
  def topic(device_id), do: "phone-adb:" <> device_id

  @doc "What `current/1` gave, as `<address>:<port>` for `adb connect`."
  def target(%{address: address, port: port}) do
    if String.contains?(address, ":"), do: "[#{address}]:#{port}", else: "#{address}:#{port}"
  end
end
