defmodule Joseph.Harness.OpenCode.Server do
  @moduledoc """
  Starts a private OpenCode server, reads its list of models and stops it.

  `opencode api GET /api/model --standalone` cannot be used: its server
  answers at once with what it has loaded, which in a new process is
  nothing. So the server is started here as `--standalone` starts it,
  `opencode serve --stdio --port 0` with a password of its own, and asked
  over HTTP until the list is complete:

    1. `GET /api/plugin` lists nothing until the plugins, the providers
       among them, have loaded. `opencode models` waits for this too.
    2. A provider then fetches the account's own list in the background
       (GitHub Copilot's drops the models the account may not use), and
       OpenCode says nowhere when that is done. So `GET /api/model` is
       read until it has stayed the same for `:settle_ms`.

  The server prints its address on a line of its own and stops when its
  input closes. It runs under GNU `timeout`, so one that does not stop is
  ended even if Joseph has gone, and its standard error is thrown away.
  Checked against OpenCode 2.3.0 and 2.4.1.

  The answers hold each provider's settings, keys among them, so nothing
  the server writes or sends is logged or given in an error.
  """

  # How long everything may take, how long the list must stay the same and
  # how often it is read. All can be set in the adapter's configuration.
  @timeout_ms 30_000
  @settle_ms 3_000
  @poll_ms 200

  @max_line 4_096

  @doc """
  The models of a server run as `command` in `dir`: `{:ok, models}`, with
  `parse` applied to the answer of `/api/model` (it gives a list, or
  `:error`), or `{:error, reason}`, where `reason` is a sentence's end that
  is safe to log. The list may be empty.
  """
  def models(command, dir, parse) do
    config = Application.get_env(:joseph, Joseph.Harness.OpenCode, [])

    limits = %{
      timeout: Keyword.get(config, :timeout_ms, @timeout_ms),
      settle: Keyword.get(config, :settle_ms, @settle_ms),
      poll: Keyword.get(config, :poll_ms, @poll_ms)
    }

    # In a process of its own, so that nothing the server writes is left in
    # the caller's mailbox.
    fn -> run(command, dir, parse, limits) end
    |> Task.async()
    |> Task.await(:infinity)
  end

  defp run(command, dir, parse, limits) do
    case System.find_executable(command) do
      nil ->
        {:error, "there is no such command"}

      executable ->
        deadline = now() + limits.timeout
        password = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        port = open(executable, dir, password, limits.timeout)

        try do
          with {:ok, url} <- address(port, "", deadline) do
            request = [base_url: url, auth: {:basic, "opencode:" <> password}]
            poll(request, parse, limits, deadline, nil)
          end
        after
          close(port)
        end
    end
  rescue
    exception -> {:error, "#{inspect(exception.__struct__)} was raised"}
  end

  defp open(executable, dir, password, timeout) do
    args = [executable, "serve", "--stdio", "--port", "0"]

    args =
      case System.find_executable("timeout") do
        nil -> args
        guard -> [guard, "--kill-after=5", "#{div(timeout, 1000) + 5}" | args]
      end

    Port.open({:spawn_executable, System.find_executable("sh") || "/bin/sh"}, [
      :binary,
      :exit_status,
      :use_stdio,
      :hide,
      line: @max_line,
      cd: dir,
      env: Joseph.ServerEnv.port([{"OPENCODE_PASSWORD", password}]),
      args: ["-c", ~s(exec "$@" 2>/dev/null), "sh" | args]
    ])
  end

  # The line with the server's address. Only an address on this machine is
  # taken, since the password is sent to it.
  defp address(port, partial, deadline) do
    receive do
      {^port, {:data, {:noeol, part}}} when byte_size(partial) < @max_line ->
        address(port, partial <> part, deadline)

      {^port, {:data, {_end, part}}} ->
        case Jason.decode(partial <> part) do
          {:ok, %{"url" => "http://127.0.0.1:" <> _ = url}} -> {:ok, url}
          _other -> address(port, "", deadline)
        end

      {^port, {:exit_status, status}} ->
        {:error, "it exited with #{status}"}
    after
      max(deadline - now(), 0) -> {:error, "its server did not start in time"}
    end
  end

  # `last` is the list last read and since when it has been that, once the
  # plugins have loaded. At the deadline the last list read is taken.
  defp poll(request, parse, limits, deadline, last) do
    case read(request, parse, last, deadline) do
      {:ok, models} ->
        last =
          case last do
            {^models, since} -> {models, since}
            _changed -> {models, now()}
          end

        {_models, since} = last

        if now() - since >= limits.settle or now() >= deadline,
          do: {:ok, models},
          else: again(request, parse, limits, deadline, last)

      :loading ->
        if now() >= deadline,
          do: {:error, "its providers did not load in time"},
          else: again(request, parse, limits, deadline, last)

      {:error, reason} ->
        case last do
          {models, _since} -> {:ok, models}
          nil -> {:error, reason}
        end
    end
  end

  defp again(request, parse, limits, deadline, last) do
    Process.sleep(limits.poll)
    poll(request, parse, limits, deadline, last)
  end

  defp read(request, parse, nil, deadline) do
    with {:ok, %{"data" => [_ | _]}} <- get(request, "/api/plugin", deadline) do
      read(request, parse, :loaded, deadline)
    else
      {:ok, _no_plugins_yet} -> :loading
      error -> error
    end
  end

  defp read(request, parse, _loaded, deadline) do
    with {:ok, answer} <- get(request, "/api/model", deadline) do
      case parse.(answer) do
        models when is_list(models) -> {:ok, models}
        :error -> {:error, "there was no list of models"}
      end
    end
  end

  defp get(request, path, deadline) do
    options =
      [
        url: path,
        retry: false,
        redirect: false,
        decode_body: false,
        receive_timeout: max(deadline - now(), 1_000)
      ] ++ request

    case Req.get(options) do
      {:ok, %{status: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, answer} -> {:ok, answer}
          {:error, _} -> {:error, "an answer was not JSON"}
        end

      {:ok, %{status: status}} ->
        {:error, "its server answered #{status}"}

      {:error, exception} ->
        {:error, "its server could not be asked (#{inspect(exception.__struct__)})"}
    end
  end

  # Closing its input stops the server.
  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> true
  end

  defp now, do: System.monotonic_time(:millisecond)
end
