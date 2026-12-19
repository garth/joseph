defmodule Joseph.Subscriptions.Connection do
  @moduledoc """
  The server's connection to its MQTT broker. It runs a `tortoise311`
  connection (`Tortoise311.Connection`, MQTT 3.1.1 over TCP) subscribed,
  at QoS 0, to the topic filters `Joseph.Subscriptions.Dispatcher` asks
  for, with `Joseph.Subscriptions.Handler` handing it every message.

  `tortoise311` connects again by itself when the broker goes, waiting
  longer each time up to a minute. It starts with a clean session and
  keeps the session on the reconnects that follow, and at QoS 0 the
  broker queues nothing for it while it is away. A message sent again,
  the broker's retained copy at every subscribe or anything replayed,
  is caught by the dispatcher, which notifies only a state the user has
  not been told (`Joseph.Subscriptions.Told`). What was published while
  the server was not connected is missed.

  With no filter to subscribe to, it does not connect. When the filters
  change, the `tortoise311` connection is stopped and started again with
  the new ones; filters change only when a subscription's file does. If
  the connection stops for any other reason it is started again after
  `:restart_after`.

  The broker must be on this machine (a loopback address or
  `localhost`): the connection is not encrypted, and the password would
  cross the network as written. A broker elsewhere is logged, and the
  server does not connect. The password is read from `:password_file`
  each time the connection starts, and `Joseph.Subscriptions.LogFilter`
  keeps it out of the log.

  Options: `:name`; `:dispatcher`; `:url` (`mqtt://host:port`);
  `:username`; `:password_file`; `:client_id` (default `joseph`);
  `:keep_alive`, in seconds (default 60); `:backoff`, `tortoise311`'s
  `min_interval` and `max_interval` in milliseconds; `:restart_after`,
  in milliseconds (default 5 s).
  """

  use GenServer

  require Logger

  alias Joseph.Subscriptions.{Dispatcher, Handler, LogFilter}

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Where the connection stands: `:connected`, `:connecting` (or trying
  again), `:idle` (nothing to subscribe to), or `{:error, reason}` when
  its settings keep it from connecting at all.
  """
  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      dispatcher: Keyword.get(opts, :dispatcher, Dispatcher),
      username: opts[:username],
      password_file: opts[:password_file],
      client_id: Keyword.get(opts, :client_id, "joseph"),
      keep_alive: Keyword.get(opts, :keep_alive, 60),
      backoff: Keyword.get(opts, :backoff, min_interval: 1_000, max_interval: 60_000),
      restart_after: Keyword.get(opts, :restart_after, 5_000),
      status: :idle,
      address: nil,
      filters: [],
      pid: nil,
      ever_up: false
    }

    case address(opts[:url]) do
      {:ok, address} ->
        Dispatcher.watch(state.dispatcher)
        filters = Dispatcher.filters(state.dispatcher)
        {:ok, start(%{state | address: address, filters: filters})}

      {:error, reason, message} ->
        Logger.error("Not connecting to the MQTT broker: #{message}")
        {:ok, %{state | status: {:error, reason}}}
    end
  end

  defp address(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "mqtt", host: host, port: port} when is_binary(host) and host != "" ->
        if local?(host),
          do: {:ok, {host, port || 1883}},
          else:
            {:error, :not_local,
             "#{host} is not this machine, and the connection is not encrypted"}

      _ ->
        {:error, :bad_url, "#{inspect(url)} is not an address of the form mqtt://host:port"}
    end
  end

  defp address(url), do: {:error, :bad_url, "#{inspect(url)} is not an address"}

  defp local?("localhost"), do: true

  defp local?(host) do
    case host
         |> String.trim_leading("[")
         |> String.trim_trailing("]")
         |> String.to_charlist()
         |> :inet.parse_address() do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  @impl true
  def handle_info({:mqtt_status, :up}, state) do
    {host, port} = state.address
    again = if state.ever_up, do: " again", else: ""
    Logger.info("Connected#{again} to the MQTT broker at #{host}:#{port}")
    {:noreply, %{state | status: :connected, ever_up: true}}
  end

  def handle_info({:mqtt_status, :down}, state) do
    if state.status == :connected do
      {host, port} = state.address
      Logger.warning("Lost the MQTT broker at #{host}:#{port}; trying again")
    end

    {:noreply, %{state | status: :connecting}}
  end

  def handle_info({:mqtt_status, _other}, state), do: {:noreply, state}

  def handle_info({:subscription_filters, filters}, %{status: {:error, _}} = state),
    do: {:noreply, %{state | filters: filters}}

  def handle_info({:subscription_filters, filters}, state) do
    {:noreply, state |> stop() |> Map.put(:filters, filters) |> start()}
  end

  def handle_info({:EXIT, pid, reason}, %{pid: pid} = state) do
    Logger.warning(
      "The MQTT connection stopped (#{short(reason)}); starting it again in " <>
        "#{div(state.restart_after, 1000)} s"
    )

    Process.send_after(self(), :restart, state.restart_after)
    {:noreply, %{state | pid: nil, status: :connecting}}
  end

  def handle_info(:restart, %{pid: nil, status: :connecting} = state),
    do: {:noreply, start(state)}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: stop(state)

  defp start(%{filters: []} = state), do: %{state | status: :idle}

  defp start(state) do
    {host, port} = state.address

    with {:ok, password} <- password(state),
         :ok <- LogFilter.hide(password),
         {:ok, pid} <-
           Tortoise311.Connection.start_link(
             client_id: state.client_id,
             server: {Tortoise311.Transport.Tcp, host: host, port: port},
             user_name: state.username,
             password: password,
             keep_alive: state.keep_alive,
             backoff: state.backoff,
             subscriptions: Enum.map(state.filters, &{&1, 0}),
             handler: {Handler, owner: self(), dispatcher: state.dispatcher}
           ) do
      %{state | pid: pid, status: :connecting}
    else
      {:error, reason} ->
        Logger.warning(
          "Could not start the MQTT connection (#{short(reason)}); trying again in " <>
            "#{div(state.restart_after, 1000)} s"
        )

        Process.send_after(self(), :restart, state.restart_after)
        %{state | pid: nil, status: :connecting}
    end
  end

  defp password(%{password_file: nil}), do: {:ok, nil}

  defp password(%{password_file: path}) do
    case File.read(path) do
      {:ok, text} ->
        {:ok, String.trim_trailing(text)}

      {:error, reason} ->
        {:error, "the password file #{path} cannot be read: #{:file.format_error(reason)}"}
    end
  end

  # Stops the tortoise311 connection, and waits for its name to be free.
  defp stop(%{pid: nil} = state), do: state

  defp stop(%{pid: pid} = state) do
    ref = Process.monitor(pid)
    Process.unlink(pid)
    Process.exit(pid, :shutdown)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      5_000 -> Process.exit(pid, :kill)
    end

    wait_unregistered(state.client_id, 50)
    %{state | pid: nil, status: :idle}
  end

  defp wait_unregistered(_client_id, 0), do: :ok

  defp wait_unregistered(client_id, tries) do
    case Registry.lookup(Tortoise311.Registry, {Tortoise311.Connection, client_id}) do
      [] ->
        :ok

      _ ->
        Process.sleep(10)
        wait_unregistered(client_id, tries - 1)
    end
  end

  defp short(reason) when is_binary(reason), do: reason
  defp short(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp short({reason, _detail}) when is_atom(reason), do: Atom.to_string(reason)
  defp short(_reason), do: "an error"
end
