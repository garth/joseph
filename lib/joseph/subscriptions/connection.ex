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
  the connection stops for any other reason, or cannot be started, it is
  started again after `:restart_after`, twice as long after each failure
  in a row up to `:max_restart_after`. Only one try is ever pending: a
  change of filters while one waits starts at once and replaces it.

  The broker must be on this machine: a Unix socket
  (`unix:///run/mosquitto/joseph.sock`), a loopback address or
  `localhost`. The connection is not encrypted, so the password would
  cross the network as written. A broker elsewhere is logged, and the
  server does not connect. A loopback port is not proof of who answers:
  while the broker is down, any local user can listen on its port and
  be sent the password. A Unix socket in a folder only the broker can
  write to closes that gap.

  The password is read from `:password_file` each time the connection
  starts, and never kept in this process's state.
  `Joseph.Subscriptions.LogFilter` looks for it in what is logged.

  Options: `:name`; `:dispatcher`; `:url` (`mqtt://host:port` or
  `unix:///path`); `:username`; `:password_file`; `:client_id` (default
  `joseph`); `:keep_alive`, in seconds (default 60); `:backoff`,
  `tortoise311`'s `min_interval` and `max_interval` in milliseconds;
  `:restart_after` and `:max_restart_after`, in milliseconds (default
  5 s and 60 s); `:subscribe_window`, for how many milliseconds after
  a subscribe a message may be the broker's retained copy
  (`Joseph.Subscriptions.Handler`, default 5 s).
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
      subscribe_window: Keyword.get(opts, :subscribe_window, 5_000),
      backoff: Keyword.get(opts, :backoff, min_interval: 1_000, max_interval: 60_000),
      restart_after: Keyword.get(opts, :restart_after, 5_000),
      max_restart_after: Keyword.get(opts, :max_restart_after, 60_000),
      # How long the next try waits, and the one pending: {timer, token}.
      retry_in: Keyword.get(opts, :restart_after, 5_000),
      retry: nil,
      forget_after: Keyword.get(opts, :forget_after, 5_000),
      status: :idle,
      address: nil,
      filters: [],
      pid: nil,
      ever_up: false
    }

    case check(opts) do
      {:ok, address} ->
        Dispatcher.watch(state.dispatcher)
        filters = Dispatcher.filters(state.dispatcher)
        {:ok, start(%{state | address: address, filters: filters})}

      {:error, reason, message} ->
        Logger.error("Not connecting to the MQTT broker: #{message}")
        {:ok, %{state | status: {:error, reason}}}
    end
  end

  # A password needs a user to log in as: one without is refused, as the
  # NixOS module refuses it, so that it is never sent to the broker with
  # no user.
  defp check(opts) do
    if opts[:password_file] not in [nil, ""] and opts[:username] in [nil, ""],
      do: {:error, :bad_login, "a password file is given without a username"},
      else: address(opts[:url])
  end

  defp address(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{userinfo: info} when info not in [nil, ""] ->
        {:error, :bad_url,
         "the address holds a user or password; give them as the username and password file"}

      %URI{scheme: "unix", host: host, path: "/" <> _ = path} when host in [nil, ""] ->
        {:ok, {:unix, path}}

      %URI{scheme: "mqtt", host: host, port: port} when is_binary(host) and host != "" ->
        if local?(host),
          do: {:ok, {host(host), port || 1883}},
          else:
            {:error, :not_local,
             "#{host} is not this machine, and the connection is not encrypted"}

      %URI{scheme: scheme} ->
        {:error, :bad_url,
         "the address (scheme #{inspect(scheme)}) is not of the form mqtt://host:port " <>
           "or unix:///path"}
    end
  end

  defp address(_url), do: {:error, :bad_url, "no address was given"}

  defp local?("localhost"), do: true

  defp local?(host) do
    case ip(host) do
      {:ok, {127, _, _, _}} -> true
      {:ok, {0, 0, 0, 0, 0, 0, 0, 1}} -> true
      _ -> false
    end
  end

  # The host as `:gen_tcp` takes it: an address as a tuple, so that `::1`
  # is not looked up as a name, and `localhost` as a list of characters.
  defp host(host) do
    case ip(host) do
      {:ok, ip} -> ip
      _ -> String.to_charlist(host)
    end
  end

  defp ip(host) do
    host
    |> String.trim_leading("[")
    |> String.trim_trailing("]")
    |> String.to_charlist()
    |> :inet.parse_address()
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  @impl true
  def handle_info({:mqtt_status, :up}, state) do
    again = if state.ever_up, do: " again", else: ""
    Logger.info("Connected#{again} to the MQTT broker at #{where(state.address)}")

    {:noreply, %{state | status: :connected, ever_up: true, retry_in: state.restart_after}}
  end

  def handle_info({:mqtt_status, :down}, state) do
    if state.status == :connected do
      Logger.warning("Lost the MQTT broker at #{where(state.address)}; trying again")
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
        seconds(state.retry_in)
    )

    {:noreply, retry(%{state | pid: nil, status: :connecting})}
  end

  def handle_info({:restart, token}, %{retry: {_timer, token}, pid: nil} = state),
    do: {:noreply, start(%{state | retry: nil})}

  def handle_info(:forget_password, %{pid: nil, filters: []} = state) do
    LogFilter.forget()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: stop(state)

  # With nothing to subscribe to, the log filter stops looking for the
  # password a little later, once whatever the old connection's
  # processes log as they stop has gone through it.
  defp start(%{filters: []} = state) do
    Process.send_after(self(), :forget_password, state.forget_after)
    %{cancel_retry(state) | status: :idle}
  end

  defp start(state) do
    state = cancel_retry(state)

    with {:ok, password} <- password(state),
         :ok <- LogFilter.hide(password),
         {:ok, pid} <-
           Tortoise311.Connection.start_link(
             client_id: state.client_id,
             server: server(state.address),
             user_name: state.username,
             password: password,
             keep_alive: state.keep_alive,
             backoff: state.backoff,
             subscriptions: Enum.map(state.filters, &{&1, 0}),
             handler:
               {Handler,
                owner: self(),
                dispatcher: state.dispatcher,
                subscribe_window: state.subscribe_window}
           ) do
      %{state | pid: pid, status: :connecting}
    else
      {:error, reason} ->
        Logger.warning(
          "Could not start the MQTT connection (#{short(reason)}); trying again in " <>
            seconds(state.retry_in)
        )

        retry(%{state | pid: nil, status: :connecting})
    end
  end

  # The one pending try, and the wait for the one after it.
  defp retry(state) do
    state = cancel_retry(state)
    token = make_ref()
    timer = Process.send_after(self(), {:restart, token}, state.retry_in)

    %{
      state
      | retry: {timer, token},
        retry_in: min(state.retry_in * 2, max(state.max_restart_after, state.restart_after))
    }
  end

  defp cancel_retry(%{retry: nil} = state), do: state

  defp cancel_retry(%{retry: {timer, _token}} = state) do
    Process.cancel_timer(timer)
    %{state | retry: nil}
  end

  defp server({:unix, path}),
    do: {Tortoise311.Transport.Tcp, host: {:local, String.to_charlist(path)}, port: 0}

  defp server({host, port}), do: {Tortoise311.Transport.Tcp, host: host, port: port}

  defp where({:unix, path}), do: path
  defp where({host, port}) when is_tuple(host), do: "#{:inet.ntoa(host)}:#{port}"
  defp where({host, port}), do: "#{host}:#{port}"

  defp seconds(ms) when ms < 1000, do: "#{ms} ms"
  defp seconds(ms), do: "#{div(ms, 1000)} s"

  defp password(%{password_file: nil}), do: {:ok, nil}

  defp password(%{password_file: path}) do
    case File.read(path) do
      {:ok, text} ->
        {:ok, chomp(text)}

      {:error, reason} ->
        {:error, "the password file #{path} cannot be read: #{:file.format_error(reason)}"}
    end
  end

  # One line ending, as `echo` or an editor leaves it, is not part of the
  # password; any other white space is.
  defp chomp(text) do
    cond do
      String.ends_with?(text, "\r\n") -> binary_part(text, 0, byte_size(text) - 2)
      String.ends_with?(text, "\n") -> binary_part(text, 0, byte_size(text) - 1)
      true -> text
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
