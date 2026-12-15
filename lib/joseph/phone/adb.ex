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
  logged-in session and not provably the phone (`Joseph.Phone`). So the
  server does not take the app's word for whose address it is. An address
  is taken only when the server itself knows it as the phone's
  (`Joseph.Phone.Tailnet`: the tailnet's own list of nodes, or the
  addresses the configuration names), inside the tailnet's range
  (`config :joseph, :phone, tailnet:`) and with a port from 1024 up. So
  a report cannot point `adb` at this machine, at another node, or
  anywhere outside the tailnet, where something could pose as the phone.
  What is left to the app is the port, on the phone itself. And the first
  app to report a phone's address keeps it: one enrolled later cannot
  become the target by reporting later.

  Pairing, which makes the phone trust this server's adb key, is done
  once by hand and is no part of this.
  """

  import Ecto.Query

  require Logger

  alias Joseph.Auth.Device
  alias Joseph.Phone
  alias Joseph.Phone.{Key, Tailnet}
  alias Joseph.Repo

  @pubsub Joseph.PubSub

  # The ranges Tailscale and Headscale give addresses from.
  @tailnet ["100.64.0.0/10", "fd7a:115c:a1e0::/48"]
  @kinds ["tls", "tcp"]
  @ask_timeout 5_000
  # A report this new is taken as the phone's present word, with no need
  # to ask again.
  @fresh_ms 3_000
  # How often an unchanged report's time is written again, in seconds.
  @same_after 30

  @doc """
  Records what the app on `device_id` says: a map with `"address"`,
  `"port"` and `"kind"` (`"tls"` for Wireless debugging, `"tcp"` for a
  fixed port), or one with no port when the phone found no adb listening.

  An address is taken only when all of this holds, and what is stored is
  the address as the server writes it, never the app's own text:

    * it is an IP address written plainly, inside the tailnet's range,
      with a port from 1024 up;
    * the server itself knows it as the phone's (`Joseph.Phone.Tailnet`):
      so not this machine's own, not another node's, and not an address
      of the tailnet's own services;
    * no other device's app holds it. The first app to report a phone's
      address keeps it until that device is logged out or its app
      disconnected for good, so an app enrolled later cannot take adb's
      address over by reporting.

  Returns `:ok`, or `{:error, reason}`, in which case what was recorded
  before stays: `:invalid`, `:not_the_phone`, `:unchecked` when the
  server could not find out whose the address is, or `{:held, device_id}`.
  """
  def report(device_id, %{"port" => nil}), do: store(device_id, nil, nil, nil, nil)

  def report(device_id, %{"address" => address, "port" => port, "kind" => kind})
      when is_binary(address) and is_integer(port) and kind in @kinds do
    with true <- port in 1024..65_535 || {:error, :invalid},
         {:ok, ip} <- parsed(address),
         true <- in_range?(ip) || {:error, :invalid},
         {:ok, node} <- Tailnet.phone(ip),
         address = ip |> :inet.ntoa() |> to_string(),
         :ok <- free(device_id, address) do
      store(device_id, address, port, kind, node)
    end
  end

  def report(_device_id, _report), do: {:error, :invalid}

  defp parsed(address) do
    case Tailnet.parse(address) do
      {:ok, ip} -> {:ok, ip}
      :error -> {:error, :invalid}
    end
  end

  # An address belongs to the first device whose app reported it.
  defp free(device_id, address) do
    holder =
      Repo.one(
        from k in Key,
          join: d in Device,
          on: d.id == k.device_id,
          where: k.adb_address == ^address and k.device_id != ^device_id and is_nil(d.revoked_at),
          order_by: k.adb_at,
          limit: 1,
          select: k.device_id
      )

    if holder, do: {:error, {:held, holder}}, else: :ok
  end

  # A report that says what is already recorded is not written again for
  # a while, and tells nobody but whoever waits for it.
  defp store(device_id, address, port, kind, node) do
    now = DateTime.utc_now()
    key = Repo.one(from k in Key, where: k.device_id == ^device_id)

    cond do
      key == nil ->
        {:error, :invalid}

      {key.adb_address, key.adb_port, key.adb_kind} != {address, port, kind} or key.adb_at == nil ->
        Repo.update_all(from(k in Key, where: k.device_id == ^device_id),
          set: [adb_address: address, adb_port: port, adb_kind: kind, adb_node: node, adb_at: now]
        )

        Logger.info("Phone: the app on device #{device_id} reports that where adb is has changed")
        Phoenix.PubSub.broadcast(@pubsub, topic(device_id), {:phone_adb, device_id})
        Phoenix.PubSub.broadcast(@pubsub, Phone.topic(), {:phone_changed, device_id})
        :ok

      true ->
        if DateTime.diff(now, key.adb_at) >= @same_after do
          Repo.update_all(from(k in Key, where: k.device_id == ^device_id), set: [adb_at: now])
        end

        Phoenix.PubSub.broadcast(@pubsub, topic(device_id), {:phone_adb, device_id})
        :ok
    end
  end

  @doc """
  Whether `address` is an IP address, written plainly, inside the
  tailnet's range. It says nothing of whose it is: see `report/2`.
  """
  def tailnet?(address) when is_binary(address) do
    case Tailnet.parse(address) do
      {:ok, ip} -> in_range?(ip)
      :error -> false
    end
  end

  def tailnet?(_address), do: false

  defp in_range?(ip), do: Enum.any?(ranges(), &within?(ip, &1))

  defp ranges do
    (Application.get_env(:joseph, :phone, [])[:tailnet] || @tailnet)
    |> Enum.flat_map(fn range ->
      with [base, bits] <- String.split(range, "/"),
           {:ok, ip} <- Tailnet.parse(base),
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

  The phone is the one whose app has an address on record, the one
  enrolled first if there are several, or failing that the app enrolled
  first. If its app is connected it is asked again first and given
  `opts[:timeout]` ms (five seconds) to answer, so the answer is as the
  phone stands now. A report made in the last few seconds is not asked
  for again, and one phone is asked by one caller at a time. Otherwise,
  or if it does not answer in time, the last report is given, with its
  time.

  Returns `{:ok, info}` with `:address`, `:port`, `:kind`, `:at` (when
  the phone said so), `:fresh` (whether it said so just now), `:connected`,
  `:device` (the device's name) and `:node` (the tailnet node the address
  is), or:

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
        fresh? = connected? and fresh?(key, opts[:timeout] || @ask_timeout)
        key = if fresh?, do: Repo.get!(Key, key.id), else: key

        info = %{
          address: key.adb_address,
          port: key.adb_port,
          kind: key.adb_kind,
          at: key.adb_at,
          fresh: fresh?,
          connected: connected?,
          device: device.name,
          node: key.adb_node
        }

        if key.adb_port, do: {:ok, info}, else: {:error, {:no_adb, info}}
    end
  end

  # The app whose address is on record, the earliest enrolled first, so
  # that nothing an app reports later changes which phone it is. With
  # none on record, the app enrolled first.
  defp phone do
    Repo.one(
      from k in Key,
        join: d in Device,
        on: d.id == k.device_id,
        where: is_nil(d.revoked_at),
        order_by: [desc: not is_nil(k.adb_port), asc: k.inserted_at, asc: k.id],
        limit: 1,
        select: {k, d}
    )
  end

  # Whether the app's report is as the phone stands now: made in the last
  # few seconds, or made in answer to being asked. One caller asks a
  # phone at a time, and the next finds the first one's answer.
  defp fresh?(key, timeout) do
    :global.trans({{__MODULE__, key.device_id}, self()}, fn ->
      at = Repo.one(from k in Key, where: k.id == ^key.id, select: k.adb_at)

      if at != nil and DateTime.diff(DateTime.utc_now(), at, :millisecond) < @fresh_ms,
        do: true,
        else: ask(key.device_id, timeout) == :ok
    end)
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
