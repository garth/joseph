defmodule Joseph.Usage.Codex.AppServer do
  @moduledoc """
  One long-lived `codex app-server`, owned by this process as a port and
  asked `account/rateLimits/read` over JSON-RPC, one message to a line.

  The app server is started at the first request and kept for the next.
  When it exits, or does not answer in time, this process stops with a
  `{:shutdown, _}` reason, so its supervisor (`Joseph.Usage.Supervisor`)
  starts a fresh one, which opens a new app server at the next request.
  Restarts therefore come at most once a poll, well inside the
  supervisor's limits.

  Codex runs in a process group of its own, started through `sh` with job
  control on, so that it and anything it starts can be stopped together: when this process stops, the group is sent
  TERM and then KILL. Codex also leaves by itself when its input closes,
  which covers this process being killed outright.
  """

  use GenServer

  require Logger

  @timeout :timer.seconds(20)
  @grace 500

  # Starts Codex in a group of its own on the port's input, says which
  # process it is, and waits for it. With job control the shell puts the
  # job in its group before `$!` is known, so the group is there when the
  # line arrives. Codex's standard error is dropped.
  @script """
  exec 2>/dev/null
  exec 3<&0 0</dev/null
  set -m
  "$0" app-server <&3 3<&- &
  exec 3<&-
  echo "joseph-pid $!"
  wait "$!"
  """

  @doc """
  Options: `:name`, `:command` (the Codex command; by default the
  harness's), `:env` (extra environment) and `:timeout` for an answer.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The answer to `account/rateLimits/read`, or `{:error, reason}`."
  def read(server \\ __MODULE__) do
    GenServer.call(server, :read, @timeout * 2)
  catch
    :exit, _reason -> {:error, :app_server_down}
  end

  @doc "The OS process ID of the running app server, or nil."
  def os_pid(server \\ __MODULE__), do: GenServer.call(server, :os_pid)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    config = Application.get_env(:joseph, Joseph.Harness.Codex, [])

    env =
      case Keyword.get(config, :home) do
        nil -> []
        home -> [{"CODEX_HOME", home}]
      end

    {:ok,
     %{
       command: Keyword.get(opts, :command) || Keyword.get(config, :command, "codex"),
       env: Enum.map(env ++ Keyword.get(opts, :env, []), fn {k, v} -> {~c"#{k}", ~c"#{v}"} end),
       timeout: Keyword.get(opts, :timeout, @timeout),
       port: nil,
       os_pid: nil,
       group?: false,
       buffer: "",
       next_id: 1,
       pending: %{}
     }}
  end

  @impl true
  def handle_call(:os_pid, _from, state), do: {:reply, state.os_pid, state}

  def handle_call(:read, from, state) do
    case open(state) do
      {:ok, state} ->
        id = state.next_id

        send_line(state.port, %{
          id: id,
          method: "account/rateLimits/read",
          params: %{excludeResetCreditDetails: true}
        })

        timer = Process.send_after(self(), {:no_answer, id}, state.timeout)
        {:noreply, %{state | next_id: id + 1, pending: Map.put(state.pending, id, {from, timer})}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    {lines, [rest]} = (state.buffer <> data) |> String.split("\n") |> Enum.split(-1)
    {:noreply, Enum.reduce(lines, %{state | buffer: rest}, &line/2)}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    Logger.warning("Codex's app server exited with status #{status}; it is started again")
    stop(%{state | port: nil}, {:exited, status})
  end

  def handle_info({:no_answer, id}, state) do
    if Map.has_key?(state.pending, id) do
      Logger.warning("Codex's app server did not answer in time; it is started again")
      stop(state, :timeout)
    else
      {:noreply, state}
    end
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state),
    do: stop(%{state | port: nil}, :port_closed)

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.port, do: close(state.port)
    if state.os_pid, do: kill_group(state)
    :ok
  end

  defp stop(state, reason) do
    for {_id, {from, timer}} <- state.pending do
      Process.cancel_timer(timer)
      GenServer.reply(from, {:error, reason})
    end

    {:stop, {:shutdown, reason}, %{state | pending: %{}}}
  end

  defp open(%{port: port} = state) when port != nil, do: {:ok, state}

  defp open(state) do
    with codex when is_binary(codex) <-
           System.find_executable(state.command) || {:error, :codex_not_found},
         sh when is_binary(sh) <- System.find_executable("sh") || {:error, :sh_not_found} do
      port =
        Port.open({:spawn_executable, sh}, [
          :binary,
          :exit_status,
          :hide,
          args: ["-c", @script, codex],
          cd: System.tmp_dir!(),
          env: state.env
        ])

      send_line(port, %{
        id: 0,
        method: "initialize",
        params: %{clientInfo: %{name: "joseph", title: "Joseph", version: version()}}
      })

      send_line(port, %{method: "initialized"})
      {:ok, %{state | port: port, buffer: ""}}
    end
  end

  # The first line is the wrapper's; the rest are Codex's. Only answers to
  # a pending request are taken, and an error keeps only its code.
  defp line("joseph-pid " <> pid, state) do
    case Integer.parse(pid) do
      {os_pid, ""} when os_pid > 1 ->
        %{state | os_pid: os_pid, group?: group_leader?(os_pid)}

      _ ->
        state
    end
  end

  defp line(text, state) do
    with {:ok, %{"id" => id} = message} <- Jason.decode(text),
         {{from, timer}, pending} <- Map.pop(state.pending, id) do
      Process.cancel_timer(timer)

      GenServer.reply(
        from,
        case message do
          %{"result" => %{} = result} -> {:ok, result}
          %{"error" => %{"code" => code}} -> {:error, {:rpc_error, code}}
          _ -> {:error, :no_result}
        end
      )

      %{state | pending: pending}
    else
      _ -> state
    end
  end

  defp send_line(port, message) do
    Port.command(port, Jason.encode!(message) <> "\n")
  rescue
    ArgumentError -> false
  end

  defp close(port) do
    Port.close(port)
  catch
    :error, _ -> :ok
  end

  # Codex has a moment to leave once its input has closed; a group still
  # there is sent TERM and then KILL. Only a group Codex was seen to lead
  # is signalled as a group, so that no other group is ever touched.
  defp kill_group(state) do
    target = if state.group?, do: "-#{state.os_pid}", else: "#{state.os_pid}"

    unless gone?(target, @grace) do
      signal("TERM", target)
      unless gone?(target, @grace * 2), do: signal("KILL", target)
    end
  end

  defp group_leader?(os_pid) do
    with {:ok, stat} <- File.read("/proc/#{os_pid}/stat"),
         [_state, _parent, group | _] <-
           stat |> String.split(") ") |> List.last() |> String.split(" ") do
      group == Integer.to_string(os_pid)
    else
      _ -> false
    end
  end

  defp gone?(target, wait) do
    cond do
      signal("0", target) != 0 -> true
      wait <= 0 -> false
      true -> Process.sleep(20) && gone?(target, wait - 20)
    end
  end

  # The shell's own `kill`, since not every system has the program.
  defp signal(name, target) do
    sh = System.find_executable("sh") || "/bin/sh"
    {_out, status} = System.cmd(sh, ["-c", ~s(kill -#{name} -- "$1" 2>/dev/null), "sh", target])
    status
  end

  defp version, do: to_string(Application.spec(:joseph, :vsn) || "0")
end
