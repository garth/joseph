defmodule Joseph.Usage.Codex.AppServer do
  @moduledoc """
  Asks Codex for the account's limits through its app server.

  `codex app-server` reads JSON-RPC requests, one to a line, on its
  standard input and writes the answers on its standard output. This
  starts one, sends `initialize` and `account/rateLimits/read`, takes the
  answer and closes it. Nothing is asked of a model, so the request uses
  none of the allowance, and Codex itself does the signing in, so the
  server never reads the account's credentials.

  Codex is started through `sh` in a process group of its own (with
  `setsid`, or the shell's job control where there is none), so that it
  and anything it started can be stopped together: Codex leaves when its
  input ends, and a group still running a moment after that is sent TERM
  and then KILL. Codex might be a wrapper script that starts the real one
  as a child, and stopping the wrapper alone would leave the child.

  The port belongs to a process of its own that the caller monitors but
  is not linked to, and that process turns anything that goes wrong into
  an error, so a crash cannot reach the caller, and nothing it raises is
  logged with its message.

  Codex marks the app server experimental. The request and its answer are
  in the schema `codex app-server generate-json-schema` prints, and this
  was checked against Codex 0.177.
  """

  @timeout :timer.seconds(20)

  # Runs Codex in a group of its own with the input the port gives the
  # shell, says which process it is, and waits for it. The shell's own
  # input is /dev/null, so only Codex holds the port's pipe, and its end
  # is Codex's end of input. Codex's standard error is dropped.
  @script """
  exec 2>/dev/null
  exec 3<&0 0</dev/null
  if command -v setsid >/dev/null 2>&1; then
    setsid "$0" app-server <&3 3<&- &
  else
    set -m
    "$0" app-server <&3 3<&- &
  fi
  exec 3<&-
  echo "joseph-pid $!"
  wait "$!"
  """

  @doc """
  The answer to `account/rateLimits/read`, or `{:error, reason}`.

  Options: `:command` (the Codex command; by default the one the harness
  is configured with), `:home` (Codex's folder, passed as `CODEX_HOME`)
  and `:timeout` in milliseconds.
  """
  def read(opts \\ []) do
    config = Application.get_env(:joseph, Joseph.Harness.Codex, [])
    command = Keyword.get(opts, :command) || Keyword.get(config, :command, "codex")
    home = Keyword.get(opts, :home) || Keyword.get(config, :home)
    timeout = Keyword.get(opts, :timeout, @timeout)

    with {:ok, codex} <- find(command, :codex_not_found),
         {:ok, sh} <- find("sh", :sh_not_found),
         {:ok, env} <- env(home) do
      run(sh, codex, env, timeout)
    end
  end

  defp find(command, error) when is_binary(command) do
    if String.valid?(command) and not String.contains?(command, <<0>>) do
      case System.find_executable(command) do
        nil -> {:error, error}
        path -> {:ok, path}
      end
    else
      {:error, error}
    end
  end

  defp find(_command, error), do: {:error, error}

  defp env(nil), do: {:ok, []}

  defp env(home) when is_binary(home) do
    if String.valid?(home) and not String.contains?(home, <<0>>),
      do: {:ok, [{~c"CODEX_HOME", String.to_charlist(home)}]},
      else: {:error, :bad_home}
  end

  defp env(_home), do: {:error, :bad_home}

  @doc false
  # Runs `sh` with Codex and the environment given, which `read/1` has
  # checked. Public so that a test can give it what makes the port fail.
  def run(sh, codex, env, timeout) do
    parent = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          try do
            ask(sh, codex, env, timeout, &send(parent, {ref, :group, &1}))
          rescue
            error -> {:error, {:crashed, error.__struct__}}
          catch
            kind, _reason -> {:error, {:crashed, kind}}
          end

        send(parent, {ref, :result, result})
      end)

    result =
      receive do
        {^ref, :result, result} -> result
        {:DOWN, ^monitor, :process, ^pid, _reason} -> {:error, :crashed}
      after
        timeout + 1_000 ->
          Process.exit(pid, :kill)
          {:error, :timeout}
      end

    Process.demonitor(monitor, [:flush])

    receive do
      {^ref, :result, _late} -> :ok
    after
      0 -> :ok
    end

    receive do
      {^ref, :group, os_pid} -> stop(sh, os_pid)
    after
      0 -> :ok
    end

    result
  end

  # Once its input has closed, Codex has a moment to leave. A group that
  # is still there is asked to stop and then killed, so that nothing is
  # left over from a poll.
  @grace 500

  @doc false
  def stop(sh, os_pid) do
    target = target(os_pid)

    unless gone?(sh, target, @grace) do
      signal(sh, "TERM", target)
      unless gone?(sh, target, @grace * 2), do: signal(sh, "KILL", target)
    end

    :ok
  end

  # The whole group when Codex leads one of its own, which is checked
  # first so that no other group is ever signalled; Codex alone when that
  # cannot be checked.
  defp target(os_pid) do
    pid = Integer.to_string(os_pid)
    if group_leader?(os_pid), do: "-" <> pid, else: pid
  end

  defp group_leader?(os_pid) do
    # The fields after the command's name, which is in brackets and may
    # hold anything, brackets included.
    with {:ok, stat} <- File.read("/proc/#{os_pid}/stat"),
         [_, _ | _] = parts <- String.split(stat, ") "),
         [_state, _parent, group | _] <- String.split(List.last(parts), " "),
         {^os_pid, ""} <- Integer.parse(group) do
      true
    else
      _ -> false
    end
  end

  defp gone?(sh, target, wait) do
    cond do
      not alive?(sh, target) ->
        true

      wait <= 0 ->
        false

      true ->
        Process.sleep(20)
        gone?(sh, target, wait - 20)
    end
  end

  # `kill` is the shell's own, since not every system has the program.
  defp alive?(sh, target), do: signal(sh, "0", target) == 0

  defp signal(sh, name, target) do
    {_output, status} =
      System.cmd(sh, ["-c", ~s(kill -#{name} -- "$1" 2>/dev/null), "sh", target],
        stderr_to_stdout: true
      )

    status
  end

  defp ask(sh, codex, env, timeout, started) do
    deadline = System.monotonic_time(:millisecond) + timeout

    port =
      Port.open({:spawn_executable, sh}, [
        :binary,
        :exit_status,
        :hide,
        args: ["-c", @script, codex],
        cd: System.tmp_dir!(),
        env: env
      ])

    try do
      # Which process Codex is comes first, before anything is sent, so
      # that it can be stopped however this ends.
      case await(port, "", deadline, &pid_line/1) do
        {{:ok, os_pid}, rest} ->
          started.(os_pid)
          request(port, rest, deadline)

        {error, _rest} ->
          error
      end
    after
      close(port)
    end
  end

  defp request(port, buffer, deadline) do
    send_line(port, %{
      id: 1,
      method: "initialize",
      params: %{clientInfo: %{name: "joseph", title: "Joseph", version: version()}}
    })

    send_line(port, %{method: "initialized"})

    # Without the details of reset credits, which is how Codex's own
    # clients ask when they poll.
    send_line(port, %{
      id: 2,
      method: "account/rateLimits/read",
      params: %{excludeResetCreditDetails: true}
    })

    port |> await(buffer, deadline, &answer/1) |> elem(0)
  end

  # A Codex that has already left closes the port, and writing to it then
  # raises. Its exit status is still in the mailbox, where `await/4` finds
  # it.
  defp send_line(port, message) do
    Port.command(port, Jason.encode!(message) <> "\n")
  rescue
    ArgumentError -> false
  end

  # Reads lines until `match` gives something for one, and returns that
  # with what is left after the line.
  defp await(port, buffer, deadline, match) do
    case find_line(buffer, match) do
      {:found, result, rest} ->
        {result, rest}

      {:more, rest} ->
        left = max(deadline - System.monotonic_time(:millisecond), 0)

        receive do
          {^port, {:data, data}} -> await(port, rest <> data, deadline, match)
          {^port, {:exit_status, status}} -> {{:error, {:exited, status}}, ""}
        after
          left -> {{:error, :timeout}, ""}
        end
    end
  end

  defp find_line(buffer, match) do
    case String.split(buffer, "\n", parts: 2) do
      [line, rest] ->
        case match.(line) do
          nil -> find_line(rest, match)
          result -> {:found, result, rest}
        end

      [partial] ->
        {:more, partial}
    end
  end

  defp pid_line("joseph-pid " <> pid) do
    case Integer.parse(pid) do
      {os_pid, ""} when os_pid > 1 -> {:ok, os_pid}
      _ -> {:error, :no_pid}
    end
  end

  defp pid_line(_line), do: nil

  # The answer to the second request. Everything else Codex writes is a
  # notification or the answer to `initialize`. An error's message is
  # Codex's own text, which is not kept: only its code.
  defp answer(line) do
    case Jason.decode(line) do
      {:ok, %{"id" => 2, "result" => %{} = result}} ->
        {:ok, result}

      {:ok, %{"id" => 2, "error" => %{"code" => code}}} when is_integer(code) ->
        {:error, {:rpc_error, code}}

      {:ok, %{"id" => 2}} ->
        {:error, :no_result}

      _ ->
        nil
    end
  end

  defp close(port) do
    Port.close(port)
  catch
    :error, _reason -> :ok
  end

  defp version, do: to_string(Application.spec(:joseph, :vsn) || "0")
end
