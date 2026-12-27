defmodule Joseph.Usage.Codex.AppServer do
  @moduledoc """
  One long-lived `codex app-server`, owned by this process as a port and
  asked `account/rateLimits/read` over JSON-RPC, one message to a line.

  The app server is started at the first request and kept for the next,
  until `:idle` (`app_server_idle` in `config :joseph, :usage`, ten
  minutes) passes with no request: then it is stopped, as below, and the
  next request starts a fresh one. Starting Codex is not free (it fetches
  the git state of its folder, among other things), so it is only started
  when the collector has a poll to make. When it exits, or does not answer in time, this process stops with a
  `{:shutdown, _}` reason, so its supervisor (`Joseph.Usage.Supervisor`)
  starts a fresh one, which opens a new app server at the next request.
  Restarts therefore come at most once a poll, well inside the
  supervisor's limits.

  Codex runs in a process group of its own, started through `bash` with
  job control on, so that it and anything it starts can be stopped
  together: when this process stops, the group is sent TERM and then
  KILL. Where there is no `bash`, `sh` starts it. That can be a dash with
  no job control away from a terminal, and then Codex gets no group. Codex
  also leaves by itself when its input closes, which covers this process
  being killed outright.
  """

  use GenServer

  require Logger

  @timeout :timer.seconds(20)
  @grace 500
  # The longest line taken from Codex. An answer about rate limits is a
  # few hundred bytes; anything this long without an end is not one.
  @max_line 1_048_576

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
  harness's), `:env` (extra environment), `:timeout` for an answer,
  `:max_line`, the longest line taken, in bytes, `:idle`, how long the
  app server is kept with no request, and `:folder`, the folder Codex runs
  in (by default `usage-codex` in the runtime location; a test's own).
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
       # Without the server's own variables, as an agent is started.
       env: Joseph.ServerEnv.port(env ++ Keyword.get(opts, :env, [])),
       folder: Keyword.get(opts, :folder),
       timeout: Keyword.get(opts, :timeout, @timeout),
       max_line: Keyword.get(opts, :max_line, @max_line),
       idle: Keyword.get_lazy(opts, :idle, fn -> Joseph.Usage.setting(:app_server_idle) end),
       idle_timer: nil,
       port: nil,
       os_pid: nil,
       group?: false,
       first_line?: true,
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
        state = %{state | next_id: id + 1, pending: Map.put(state.pending, id, {from, timer})}
        {:noreply, arm_idle(state)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    {lines, [rest]} = (state.buffer <> data) |> String.split("\n") |> Enum.split(-1)
    state = Enum.reduce(lines, %{state | buffer: rest}, &line/2)

    if byte_size(rest) > state.max_line do
      Logger.warning("Codex's app server sent a line too long to read; it is started again")
      stop(state, :line_too_long)
    else
      {:noreply, state}
    end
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

  # No request for `:idle`: the app server is stopped, and this process
  # stays to start a fresh one at the next request. One with a request
  # still out is given another spell.
  def handle_info({:idle, ref}, %{idle_timer: ref} = state) do
    cond do
      state.pending != %{} ->
        {:noreply, arm_idle(state)}

      state.port != nil ->
        close(state.port)
        if state.os_pid, do: kill_group(state)

        {:noreply, %{state | port: nil, os_pid: nil, group?: false, buffer: "", idle_timer: nil}}

      true ->
        {:noreply, %{state | idle_timer: nil}}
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

  defp arm_idle(state) do
    # A spell's message names its own reference, so an earlier one that
    # arrives late is passed over.
    ref = make_ref()
    Process.send_after(self(), {:idle, ref}, state.idle)
    %{state | idle_timer: ref}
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
         sh when is_binary(sh) <- shell() || {:error, :sh_not_found},
         {:ok, home} <- home(state.folder) do
      port =
        Port.open({:spawn_executable, sh}, [
          :binary,
          :exit_status,
          :hide,
          args: ["-c", @script, codex],
          cd: home,
          env: state.env
        ])

      send_line(port, %{
        id: 0,
        method: "initialize",
        params: %{clientInfo: %{name: "joseph", title: "Joseph", version: version()}}
      })

      send_line(port, %{method: "initialized"})
      {:ok, %{state | port: port, buffer: "", first_line?: true}}
    end
  end

  defp shell, do: System.find_executable("bash") || System.find_executable("sh")

  # Codex starts in a folder of the server's own (0700) under the runtime
  # location, not in the shared temporary directory, where another user
  # could have put files for it to find. Codex reads the configuration of
  # the folder it runs in, so `Joseph.Paths.private_dir/1` checks the
  # folder and those above it. When the check fails Codex is not run, the
  # poll is skipped and the reason is logged.
  defp home(folder) do
    folder = folder || Path.join(Joseph.Paths.get(:runtime), "usage-codex")

    case Joseph.Paths.private_dir(folder) do
      {:ok, dir} ->
        {:ok, dir}

      {:error, reason} ->
        Logger.error("Codex's usage is not polled: #{reason}")
        {:error, {:unsafe_folder, reason}}
    end
  end

  # The first line is the wrapper's, and only the first: a `joseph-pid`
  # line from Codex later on is not believed. The rest are Codex's, and
  # only an answer to a pending request is taken: a message with `id` and
  # `result` or `error` and no `method`. A request from Codex (`id` and
  # `method`) and a notification (no `id`) are passed over. An error
  # keeps only its code.
  defp line(text, %{first_line?: true} = state) do
    state = %{state | first_line?: false}

    with "joseph-pid " <> pid <- text,
         {os_pid, ""} when os_pid > 1 <- Integer.parse(pid) do
      %{state | os_pid: os_pid, group?: group_leader?(os_pid)}
    else
      _ -> line(text, state)
    end
  end

  defp line(text, state) do
    with {:ok, %{"id" => id} = message} when not is_map_key(message, "method") <-
           Jason.decode(text),
         true <- is_map_key(message, "result") or is_map_key(message, "error"),
         {{from, timer}, pending} <- Map.pop(state.pending, id) do
      Process.cancel_timer(timer)

      GenServer.reply(
        from,
        case message do
          %{"result" => %{} = result} -> {:ok, result}
          %{"error" => %{"code" => code}} when is_integer(code) -> {:error, {:rpc_error, code}}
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

  # The shell's own `kill`, since not every system has the program. The
  # signal goes after `-s`, since dash refuses a `--` that follows `-TERM`.
  defp signal(name, target) do
    sh = System.find_executable("sh") || "/bin/sh"

    {_out, status} =
      System.cmd(sh, ["-c", ~s(kill -s #{name} -- "$1" 2>/dev/null), "sh", target],
        env: Joseph.ServerEnv.child()
      )

    status
  end

  defp version, do: to_string(Application.spec(:joseph, :vsn) || "0")
end
