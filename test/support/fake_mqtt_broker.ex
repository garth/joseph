defmodule Joseph.FakeMqttBroker do
  @moduledoc """
  A broker for tests of `Joseph.Subscriptions.Connection`: it listens on
  a free loopback port (`start/1`) or a Unix socket (`start_unix/1`),
  accepts one connection at a time, and lets the
  test read the packets the client sends and write what it should get.
  Packets are read and written with `tortoise311`'s own code.
  """

  alias Tortoise311.Package

  @doc "Listens on a free port of `ip`, IPv4's loopback by default."
  def start(ip \\ {127, 0, 0, 1}) do
    family = if tuple_size(ip) == 8, do: [:inet6], else: []

    {:ok, listen} =
      :gen_tcp.listen(
        0,
        family ++ [:binary, active: false, packet: :raw, reuseaddr: true, ip: ip]
      )

    {:ok, port} = :inet.port(listen)
    {listen, port}
  end

  @doc "Listens on a Unix socket at `path`, which must be short (about 100 bytes)."
  def start_unix(path) do
    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :raw,
        ifaddr: {:local, String.to_charlist(path)}
      ])

    listen
  end

  def accept(listen, timeout \\ 5_000), do: :gen_tcp.accept(listen, timeout)

  @doc "The next packet the client sent, decoded."
  def read(socket) do
    {:ok, <<header>>} = :gen_tcp.recv(socket, 1, 5_000)
    {len, len_bytes} = read_length(socket, 0, 0, <<>>)
    {:ok, body} = if len == 0, do: {:ok, <<>>}, else: :gen_tcp.recv(socket, len, 5_000)
    Package.decode(<<header, len_bytes::binary, body::binary>>)
  end

  defp read_length(socket, value, shift, acc) do
    {:ok, <<more::1, digit::7>> = byte} = :gen_tcp.recv(socket, 1, 5_000)
    value = value + Bitwise.bsl(digit, shift)

    if more == 1,
      do: read_length(socket, value, shift + 7, acc <> byte),
      else: {value, acc <> byte}
  end

  def write(socket, package), do: :ok = :gen_tcp.send(socket, Package.encode(package))

  @doc """
  Takes a CONNECT and answers it with `status`; when it accepts, takes
  the SUBSCRIBE that follows and grants it. Returns the CONNECT and the
  filters subscribed.
  """
  def handshake(socket, status \\ :accepted) do
    %Package.Connect{} = connect = read(socket)
    write(socket, %Package.Connack{status: status, session_present: false})

    if status == :accepted do
      %Package.Subscribe{identifier: id, topics: topics} = read(socket)
      write(socket, %Package.Suback{identifier: id, acks: Enum.map(topics, fn _ -> {:ok, 0} end)})
      {connect, Enum.map(topics, &elem(&1, 0))}
    else
      {connect, nil}
    end
  end

  @doc "Answers a CONNECT with a packet that is not a CONNACK, which crashes `tortoise311`."
  def answer_wrongly(socket) do
    %Package.Connect{} = read(socket)
    write(socket, %Package.Puback{identifier: 1})
  end

  def publish(socket, topic, payload, retain \\ false) do
    write(socket, %Package.Publish{topic: topic, payload: payload, qos: 0, retain: retain})
  end
end
