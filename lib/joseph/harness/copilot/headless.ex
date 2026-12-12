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
  under the runtime location.
  """

  @default_timeout 30_000

  @doc """
  Sends `requests`, a list of `{method, params}`, and returns
  `{:ok, answers}`, the answers in the same order, each `{:ok, result}` or
  `{:error, message}`, or `{:error, reason}` when the server could not be
  started or did not answer them all within `:timeout` milliseconds.

  Options: `:command` (default the configured Copilot command),
  `:timeout`, `:cd` (the folder to run in) and `:env`.
  """
  def call(requests, opts \\ []) when is_list(requests) do
    config = Application.get_env(:joseph, Joseph.Harness.Copilot, [])
    command = Keyword.get(opts, :command) || Keyword.get(config, :command, "copilot")
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, executable} <- executable(command),
         {:ok, dir} <- dir(opts) do
      port = open(executable, timeout, dir, Keyword.get(opts, :env, []))

      try do
        ids = Enum.to_list(1..length(requests)//1)

        Enum.zip(ids, requests)
        |> Enum.each(fn {id, {method, params}} ->
          Port.command(port, frame(%{jsonrpc: "2.0", id: id, method: method, params: params}))
        end)

        deadline = System.monotonic_time(:millisecond) + timeout

        case collect(port, ids, %{}, "", deadline) do
          {:ok, answers} -> {:ok, Enum.map(ids, &Map.fetch!(answers, &1))}
          error -> error
        end
      after
        close(port)
      end
    end
  end

  defp executable(command) do
    case System.find_executable(command) do
      nil -> {:error, :no_command}
      path -> {:ok, path}
    end
  end

  defp dir(opts) do
    dir =
      Keyword.get_lazy(opts, :cd, fn -> Path.join(Joseph.Paths.get(:runtime), "copilot-rpc") end)

    with :ok <- File.mkdir_p(dir), :ok <- File.chmod(dir, 0o700) do
      {:ok, dir}
    else
      {:error, reason} -> {:error, {:dir, reason}}
    end
  end

  defp open(executable, timeout, dir, env) do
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
      env: Enum.map(env, fn {key, value} -> {to_charlist(key), to_charlist(value)} end),
      args: ["-c", ~s(exec "$@" 2>/dev/null), "sh" | args]
    ])
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  @doc false
  def frame(message) do
    body = Jason.encode!(message)
    ["Content-Length: ", Integer.to_string(byte_size(body)), "\r\n\r\n", body]
  end

  defp collect(port, ids, answers, buffer, deadline) do
    if Enum.all?(ids, &Map.has_key?(answers, &1)) do
      {:ok, answers}
    else
      wait = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {^port, {:data, data}} ->
          {messages, rest} = parse(buffer <> data)
          collect(port, ids, Enum.reduce(messages, answers, &answer/2), rest, deadline)

        {^port, {:exit_status, status}} ->
          {:error, {:exited, status}}
      after
        wait -> {:error, :timeout}
      end
    end
  end

  defp answer(%{"id" => id, "result" => result}, answers) when is_integer(id),
    do: Map.put(answers, id, {:ok, result})

  defp answer(%{"id" => id, "error" => error}, answers) when is_integer(id) do
    message = if is_map(error), do: error["message"], else: inspect(error)
    Map.put(answers, id, {:error, message})
  end

  defp answer(_message, answers), do: answers

  @doc false
  # The whole messages at the start of `buffer`, and what is left of it.
  def parse(buffer, messages \\ []) do
    with [header, rest] <- String.split(buffer, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length:\s*(\d+)/i, header),
         length = String.to_integer(length),
         true <- byte_size(rest) >= length do
      body = binary_part(rest, 0, length)
      rest = binary_part(rest, length, byte_size(rest) - length)

      messages =
        case Jason.decode(body) do
          {:ok, %{} = message} -> [message | messages]
          _ -> messages
        end

      parse(rest, messages)
    else
      _ -> {Enum.reverse(messages), buffer}
    end
  end
end
