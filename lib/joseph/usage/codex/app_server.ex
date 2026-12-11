defmodule Joseph.Usage.Codex.AppServer do
  @moduledoc """
  Asks Codex for the account's limits through its app server.

  `codex app-server` reads JSON-RPC requests, one to a line, on its
  standard input and writes the answers on its standard output. This
  starts one, sends `initialize` and `account/rateLimits/read`, takes the
  answer and closes it: Codex leaves when its input ends, and one that
  has not left soon after is stopped. Nothing is asked
  of a model, so the request uses none of the allowance, and Codex itself
  does the signing in, so the server never reads the account's
  credentials.

  Codex marks the app server experimental. The request and its answer are
  in the schema `codex app-server generate-json-schema` prints, and this
  was checked against Codex 0.177.
  """

  @timeout :timer.seconds(20)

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

    case {System.find_executable(command), System.find_executable("sh")} do
      {nil, _sh} ->
        {:error, :codex_not_found}

      {_codex, nil} ->
        {:error, :sh_not_found}

      {codex, sh} ->
        # The port and what it sends belong to a process of their own, so
        # nothing is left in the caller's mailbox. It says which process
        # Codex is, so that Codex can be stopped however that ends.
        parent = self()
        ref = make_ref()
        task = Task.async(fn -> ask(sh, codex, home, timeout, &send(parent, {ref, &1})) end)

        result =
          case Task.yield(task, timeout + 1_000) || Task.shutdown(task, :brutal_kill) do
            {:ok, result} -> result
            _ -> {:error, :timeout}
          end

        receive do
          {^ref, os_pid} -> stop(sh, os_pid)
        after
          0 -> :ok
        end

        result
    end
  end

  # Closing the port ends Codex's input, and Codex leaves when its input
  # ends. One that does not, because it hangs or is not Codex, is asked
  # to stop and then killed, so that none is left over from a poll.
  @grace 500

  defp stop(sh, os_pid) do
    pid = Integer.to_string(os_pid)

    unless gone?(sh, pid, @grace) do
      signal(sh, "TERM", pid)
      unless gone?(sh, pid, @grace * 2), do: signal(sh, "KILL", pid)
    end

    :ok
  end

  defp gone?(sh, pid, wait) do
    cond do
      not alive?(sh, pid) ->
        true

      wait <= 0 ->
        false

      true ->
        Process.sleep(20)
        gone?(sh, pid, wait - 20)
    end
  end

  # `kill` is the shell's own, since not every system has the program.
  defp alive?(sh, pid), do: signal(sh, "0", pid) == 0

  defp signal(sh, name, pid) do
    {_output, status} =
      System.cmd(sh, ["-c", ~s(kill -#{name} "$1" 2>/dev/null), "sh", pid],
        stderr_to_stdout: true
      )

    status
  end

  defp ask(sh, codex, home, timeout, started) do
    env = if is_binary(home), do: [{~c"CODEX_HOME", String.to_charlist(home)}], else: []

    # Through a shell only to drop what Codex logs on its standard error.
    port =
      Port.open({:spawn_executable, sh}, [
        :binary,
        :exit_status,
        :hide,
        args: ["-c", ~s(exec "$0" app-server 2>/dev/null), codex],
        cd: System.tmp_dir!(),
        env: env
      ])

    # The shell gives way to Codex (`exec`), so the port's process is it.
    with {:os_pid, os_pid} <- Port.info(port, :os_pid), do: started.(os_pid)

    try do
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

      await(port, "", System.monotonic_time(:millisecond) + timeout)
    after
      close(port)
    end
  end

  # A Codex that has already left closes the port, and writing to it then
  # raises. Its exit status is still in the mailbox, where `await/3` finds
  # it.
  defp send_line(port, message) do
    Port.command(port, Jason.encode!(message) <> "\n")
  rescue
    ArgumentError -> false
  end

  defp await(port, buffer, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        {lines, rest} = lines(buffer <> data)

        case Enum.find_value(lines, &answer/1) do
          nil -> await(port, rest, deadline)
          result -> result
        end

      {^port, {:exit_status, status}} ->
        {:error, {:exited, status}}
    after
      left -> {:error, :timeout}
    end
  end

  defp lines(text) do
    parts = String.split(text, "\n")
    {Enum.drop(parts, -1), List.last(parts)}
  end

  # The answer to the second request. Everything else Codex writes is a
  # notification or the answer to `initialize`.
  defp answer(line) do
    case Jason.decode(line) do
      {:ok, %{"id" => 2, "result" => %{} = result}} -> {:ok, result}
      {:ok, %{"id" => 2, "error" => %{"message" => message}}} -> {:error, message}
      {:ok, %{"id" => 2}} -> {:error, :no_result}
      _ -> nil
    end
  end

  defp close(port) do
    Port.close(port)
  catch
    :error, _reason -> :ok
  end

  defp version, do: to_string(Application.spec(:joseph, :vsn) || "0")
end
