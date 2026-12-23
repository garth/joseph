defmodule Joseph.Harness.Copilot.Headless do
  @moduledoc """
  Asks GitHub Copilot CLI's headless server a few questions and stops it.

  `copilot --headless --stdio` is the JSON-RPC server Copilot's own SDK
  starts (`copilot-sdk` in the CLI's package). It speaks JSON-RPC 2.0 on
  standard input and output, each message framed by a `Content-Length`
  header, and its methods are described in `schemas/api.schema.json` in
  the package. Joseph uses two, both marked experimental there:
  `models.list`, the models the signed-in account may use, and
  `account.getQuota`, the account's quota snapshots. Neither uses any of
  the allowance. Checked against Copilot CLI 1.0.108.

  The server answers a request that is still running when its input
  closes with nothing, so the requests are sent and the input is kept
  open until every answer has come or the time is up. It runs under GNU
  `timeout`, so a server that hangs is ended even if this process goes,
  and its standard error is thrown away. It runs in a folder of its own
  under the runtime location, with `COPILOT_HOME` set to the configured
  `:home` when there is one.

  What the server writes is read as it comes, with limits on a header, a
  message and the whole, and only the first answer to each request sent
  is kept. The limit on the whole is also kept outside this process: the
  server's output passes through GNU `dd`, which passes on each piece as
  it reads it and stops past the limit, because a port sends what it
  reads as messages faster than they may be taken out of the mailbox.
  Without a `dd` that takes the options this needs, the server is not run
  at all (`{:error, {:dd, reason}}`), rather than run without the limit.
  Whatever is still in the mailbox when the port is closed is thrown
  away.
  """

  @default_timeout 30_000

  # Limits on what the server may write: a header, one message and
  # everything in one call. Its answers are small; these only stop a
  # server gone wrong from filling the memory.
  @max_header 8 * 1024
  @max_message 8 * 1024 * 1024
  @max_total 32 * 1024 * 1024

  @doc """
  Sends `requests`, a list of `{method, params}`, and returns
  `{:ok, answers}`, the answers in the same order, each `{:ok, result}` or
  `{:error, message}`, or `{:error, reason}` when the server could not be
  started or did not answer them all within `:timeout` milliseconds.

  Options: `:command` (default the configured Copilot command),
  `:timeout`, `:cd` (the folder to run in), `:runtime` (the runtime location the default folder is in), `:env` and `:dd` (the `dd`
  command, by default the one on the `PATH`).
  """
  def call(requests, opts \\ []) when is_list(requests) do
    config = Application.get_env(:joseph, Joseph.Harness.Copilot, [])
    command = Keyword.get(opts, :command) || Keyword.get(config, :command, "copilot")
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, executable} <- executable(command),
         {:ok, dd} <- capper(Keyword.get(opts, :dd, "dd")),
         {:ok, dir} <- dir(opts) do
      port = open(executable, timeout, dir, env(Keyword.get(opts, :env, []), config), dd)

      try do
        ids = Enum.to_list(1..length(requests)//1)

        Enum.zip(ids, requests)
        |> Enum.each(fn {id, {method, params}} ->
          Port.command(port, frame(%{jsonrpc: "2.0", id: id, method: method, params: params}))
        end)

        deadline = System.monotonic_time(:millisecond) + timeout

        case collect(port, ids, %{}, reader(), deadline) do
          {:ok, answers} -> {:ok, Enum.map(ids, &Map.fetch!(answers, &1))}
          error -> error
        end
      after
        close(port)
      end
    end
  end

  # Copilot's folder, when one is configured, so that the headless server
  # reads the same account and state as the agents do.
  defp env(env, config) do
    case Keyword.get(config, :home) do
      home when is_binary(home) and home != "" -> [{"COPILOT_HOME", home} | Enum.to_list(env)]
      _ -> env
    end
  end

  defp executable(command) do
    case System.find_executable(command) do
      nil -> {:error, :no_command}
      path -> {:ok, path}
    end
  end

  # A folder given as `:cd` is used as it is. The default is `copilot-rpc`
  # in the runtime location, which `Joseph.Paths.private_dir/1` checks with
  # the folders above it, since Copilot reads the configuration of the
  # folder it runs in. A folder that fails the check is not used.
  defp dir(opts) do
    case Keyword.fetch(opts, :cd) do
      {:ok, dir} ->
        with :ok <- File.mkdir_p(dir), :ok <- File.chmod(dir, 0o700) do
          {:ok, dir}
        else
          {:error, reason} -> {:error, {:dir, reason}}
        end

      :error ->
        runtime = Keyword.get_lazy(opts, :runtime, fn -> Joseph.Paths.get(:runtime) end)

        case Joseph.Paths.private_dir(Path.join(runtime, "copilot-rpc")) do
          {:ok, dir} ->
            {:ok, dir}

          {:error, reason} ->
            require Logger
            Logger.error("Copilot's headless server is not run: #{reason}")
            {:error, {:dir, reason}}
        end
    end
  end

  @doc false
  # The `dd` that caps the server's output, once it has shown that it
  # takes the options the cap needs (GNU's `iflag=count_bytes` and
  # `status=none`), or why there is none: the server is then not run.
  def capper(command) do
    args = ~w(if=/dev/null of=/dev/null bs=65536 count=1 iflag=count_bytes status=none)

    case System.find_executable(command) do
      nil ->
        {:error, {:dd, :not_found}}

      dd ->
        case System.cmd(dd, args, stderr_to_stdout: true, env: Joseph.ServerEnv.child()) do
          {_output, 0} -> {:ok, dd}
          {output, status} -> {:error, {:dd, {status, String.slice(String.trim(output), 0, 200)}}}
        end
    end
  rescue
    error in ErlangError -> {:error, {:dd, error.original}}
  end

  defp open(executable, timeout, dir, env, dd) do
    seconds = div(timeout, 1000) + 5
    args = [executable, "--headless", "--stdio", "--no-auto-update"]

    args =
      case System.find_executable("timeout") do
        nil -> args
        guard -> [guard, "--kill-after=5", "#{seconds}" | args]
      end

    Port.open({:spawn_executable, System.find_executable("sh") || "/bin/sh"}, [
      :binary,
      :exit_status,
      :use_stdio,
      :hide,
      cd: dir,
      # Without the server's own variables, as an agent is started.
      env: Joseph.ServerEnv.port(env),
      args: ["-c" | shell(dd, args)]
    ])
  end

  @doc false
  # Starts the server for a test, as `call/2` does, and returns the port.
  def spawn_server(command, opts) do
    config = Application.get_env(:joseph, Joseph.Harness.Copilot, [])
    {:ok, dir} = dir(opts)
    {:ok, dd} = capper(Keyword.get(opts, :dd, "dd"))

    open(
      command,
      Keyword.get(opts, :timeout, @default_timeout),
      dir,
      env(opts[:env] || [], config),
      dd
    )
  end

  # The script that runs the server: its output passes through `dd`, a
  # piece at a time as it comes (`head` would hold it back in a buffer),
  # so no more than one byte past the limit on the whole ever reaches the
  # port, and the script ends with the server's own status.
  defp shell(dd, args) do
    script = """
    dd=$1 limit=$2
    shift 2
    exec 3>&1
    status=$( { { "$@" 2>/dev/null 3>&- 4>&-; echo $? >&4; } |
      "$dd" bs=65536 count="$limit" iflag=count_bytes status=none 2>/dev/null >&3; } 4>&1 )
    exit "$status"
    """

    [script, "sh", dd, Integer.to_string(@max_total + 1) | args]
  end

  defp close(port) do
    Port.close(port)
    drain(port)
  rescue
    ArgumentError -> drain(port)
  end

  # What the port sent that was not read is dropped, so that it does not
  # stay in the caller's mailbox.
  defp drain(port) do
    receive do
      {^port, _message} -> drain(port)
    after
      0 -> :ok
    end
  end

  @doc false
  def frame(message) do
    body = Jason.encode!(message)
    ["Content-Length: ", Integer.to_string(byte_size(body)), "\r\n\r\n", body]
  end

  defp collect(port, ids, answers, reader, deadline) do
    if Enum.all?(ids, &Map.has_key?(answers, &1)) do
      {:ok, answers}
    else
      wait = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {^port, {:data, data}} ->
          case feed(reader, data) do
            {:ok, messages, reader} ->
              answers = Enum.reduce(messages, answers, &answer(&1, &2, ids))
              collect(port, ids, answers, reader, deadline)

            {:error, reason} ->
              {:error, reason}
          end

        {^port, {:exit_status, status}} ->
          {:error, {:exited, status}}
      after
        wait -> {:error, :timeout}
      end
    end
  end

  # Only an answer to a request of ours is kept, and only the first.
  defp answer(%{"id" => id} = message, answers, ids) when is_integer(id) do
    cond do
      id not in ids or Map.has_key?(answers, id) ->
        answers

      Map.has_key?(message, "result") ->
        Map.put(answers, id, {:ok, message["result"]})

      Map.has_key?(message, "error") ->
        error = message["error"]

        Map.put(
          answers,
          id,
          {:error, if(is_map(error), do: error["message"], else: inspect(error))}
        )

      true ->
        answers
    end
  end

  defp answer(_message, answers, _ids), do: answers

  @doc false
  # A reader of framed messages, fed what the server writes as it comes.
  def reader, do: %{state: {:header, ""}, total: 0}

  @doc false
  # Feeds `data` to `reader`: `{:ok, messages, reader}` with the whole
  # messages it completed, or `{:error, :too_large}` once a header, a
  # message or everything read passes its limit (`@max_header`,
  # `@max_message`, `@max_total`), or `{:error, :bad_header}`.
  def feed(%{total: total} = reader, data) do
    total = total + byte_size(data)

    if total > @max_total,
      do: {:error, :too_large},
      else: take(reader.state, data, [], total)
  end

  defp take({:header, buffer}, data, messages, total) do
    buffer = buffer <> data

    case :binary.split(buffer, "\r\n\r\n") do
      [header, rest] ->
        with true <- byte_size(header) <= @max_header || :too_large,
             [_, length] <- Regex.run(~r/content-length:\s*(\d{1,12})/i, header) || :bad_header,
             length = String.to_integer(length),
             true <- length <= @max_message || :too_large do
          take({:body, length, [], 0}, rest, messages, total)
        else
          reason when is_atom(reason) -> {:error, reason}
        end

      [_incomplete] ->
        if byte_size(buffer) > @max_header,
          do: {:error, :too_large},
          else: {:ok, Enum.reverse(messages), %{state: {:header, buffer}, total: total}}
    end
  end

  defp take({:body, length, parts, size}, data, messages, total) do
    if size + byte_size(data) < length do
      {:ok, Enum.reverse(messages),
       %{state: {:body, length, [data | parts], size + byte_size(data)}, total: total}}
    else
      wanted = length - size
      last = binary_part(data, 0, wanted)
      rest = binary_part(data, wanted, byte_size(data) - wanted)
      body = IO.iodata_to_binary(Enum.reverse([last | parts]))

      messages =
        case Jason.decode(body) do
          {:ok, %{} = message} -> [message | messages]
          _ -> messages
        end

      if rest == "",
        do: {:ok, Enum.reverse(messages), %{state: {:header, ""}, total: total}},
        else: take({:header, ""}, rest, messages, total)
    end
  end
end
