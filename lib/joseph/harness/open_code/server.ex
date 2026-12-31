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
  ended even if Joseph has gone, and without that program it is not
  started. Its standard error is thrown away, and so is what else it
  prints. Each answer is read by a deadline and up to `:max_bytes`.
  Checked against OpenCode 2.3.0 and 2.4.1.

  The answers hold each provider's settings, keys among them, so nothing
  the server writes or sends is logged or given in an error, and nothing
  raised while one is handled may crash a process, whose report would hold
  it.
  """

  # How long everything may take, how long the list must stay the same, how
  # often it is read and how large an answer may be. All can be set in the
  # adapter's configuration.
  @timeout_ms 30_000
  @settle_ms 3_000
  @poll_ms 200
  @max_bytes 16 * 1024 * 1024

  @max_line 4_096

  @doc """
  The models of a server run as `command` in `dir`: `{:ok, models}`, with
  `parse` applied to the answer of `/api/model` (it gives a list, or
  `:error`), `{:unsettled, models, reason}` when the last list read had not
  stayed the same for long enough, or `{:error, reason}`. A `reason` is a
  sentence's end that is safe to log. A list may be empty.
  """
  def models(command, dir, parse) do
    config = Application.get_env(:joseph, Joseph.Harness.OpenCode, [])

    limits = %{
      timeout: Keyword.get(config, :timeout_ms, @timeout_ms),
      settle: Keyword.get(config, :settle_ms, @settle_ms),
      poll: Keyword.get(config, :poll_ms, @poll_ms),
      max_bytes: Keyword.get(config, :max_bytes, @max_bytes)
    }

    # In a process of its own, so that nothing the server writes is left in
    # the caller's mailbox.
    fn -> run(command, dir, parse, limits) end
    |> Task.async()
    |> Task.await(:infinity)
  end

  defp run(command, dir, parse, limits) do
    with {:ok, executable} <- program(command, "there is no such command"),
         {:ok, guard} <- program("timeout", "there is no `timeout` program to end its server") do
      deadline = now() + limits.timeout
      password = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      port = open(guard, executable, dir, password, limits.timeout)

      try do
        with {:ok, url} <- address(port, "", deadline) do
          request = [base_url: url, auth: {:basic, "opencode:" <> password}]
          poll(%{port: port, request: request}, parse, limits, deadline, nil)
        end
      after
        close(port)
      end
    end
  rescue
    exception -> {:error, "#{inspect(exception.__struct__)} was raised"}
  catch
    kind, _reason -> {:error, "it ended with an uncaught #{kind}"}
  end

  defp program(name, missing) do
    case System.find_executable(name) do
      nil -> {:error, missing}
      path -> {:ok, path}
    end
  end

  defp open(guard, executable, dir, password, timeout) do
    args =
      [guard, "--kill-after=5", "#{div(timeout, 1000) + 5}", executable] ++
        ["serve", "--stdio", "--port", "0"]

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
        with {:ok, %{"url" => printed}} <- Jason.decode(partial <> part),
             {:ok, url} <- local(printed) do
          {:ok, url}
        else
          _other -> address(port, "", deadline)
        end

      {^port, {:exit_status, status}} ->
        {:error, "it exited with #{status}"}
    after
      max(deadline - now(), 0) -> {:error, "its server did not start in time"}
    end
  end

  # Plain HTTP to 127.0.0.1, with a port and no user part. The address is
  # built again from the port, so nothing else printed reaches the request.
  defp local(printed) when is_binary(printed) do
    case :uri_string.parse(printed) do
      %{scheme: "http", host: "127.0.0.1", port: port} = parts
      when is_integer(port) and port in 1..65_535 and not is_map_key(parts, :userinfo) ->
        {:ok, "http://127.0.0.1:#{port}"}

      _other ->
        :error
    end
  end

  defp local(_printed), do: :error

  # `last` is the list last read and since when it has been that, once the
  # plugins have loaded. At the deadline, or when a read fails, the last
  # list read is given as unsettled.
  defp poll(server, parse, limits, deadline, last) do
    case read(server, parse, last, limits, deadline) do
      {:ok, models} ->
        last =
          case last do
            {^models, since} -> {models, since}
            _changed -> {models, now()}
          end

        {_models, since} = last

        cond do
          now() - since >= limits.settle -> {:ok, models}
          now() >= deadline -> {:unsettled, models, "it was not the same for long enough in time"}
          true -> again(server, parse, limits, deadline, last)
        end

      :loading ->
        if now() >= deadline,
          do: {:error, "its providers did not load in time"},
          else: again(server, parse, limits, deadline, last)

      {:error, reason} ->
        case last do
          {models, _since} -> {:unsettled, models, reason}
          nil -> {:error, reason}
        end
    end
  end

  defp again(server, parse, limits, deadline, last) do
    pause(server.port, now() + limits.poll)
    poll(server, parse, limits, deadline, last)
  end

  # Waits until `until`, dropping what the server prints.
  defp pause(port, until) do
    left = until - now()

    if left > 0 do
      receive do
        {^port, {:data, _line}} -> pause(port, until)
      after
        left -> :ok
      end
    end
  end

  defp read(server, parse, nil, limits, deadline) do
    with {:ok, %{"data" => [_ | _]}} <- get(server, "/api/plugin", limits, deadline) do
      read(server, parse, :loaded, limits, deadline)
    else
      {:ok, _no_plugins_yet} -> :loading
      error -> error
    end
  end

  defp read(server, parse, _loaded, limits, deadline) do
    with {:ok, answer} <- get(server, "/api/model", limits, deadline) do
      case parse.(answer) do
        models when is_list(models) -> {:ok, models}
        :error -> {:error, "there was no list of models"}
      end
    end
  end

  # Asks in a process of its own, which is ended at the deadline however the
  # answer arrives. The last read has a second at least.
  defp get(%{port: port, request: request}, path, limits, deadline) do
    left = max(deadline - now(), 1_000)
    task = Task.async(fn -> ask(request, path, limits.max_bytes, left) end)
    await(port, task, now() + left)
  end

  defp await(port, %Task{ref: ref} = task, until) do
    receive do
      {^ref, answer} ->
        Process.demonitor(ref, [:flush])
        answer

      {^port, {:data, _line}} ->
        if now() < until, do: await(port, task, until), else: give_up(task)
    after
      max(until - now(), 0) -> give_up(task)
    end
  end

  defp give_up(task) do
    Task.shutdown(task, :brutal_kill)
    {:error, "its server did not answer in time"}
  end

  defp ask(request, path, max_bytes, left) do
    collect = fn {:data, data}, {sent, response} ->
      body = response.body <> data

      if byte_size(body) > max_bytes,
        do: {:halt, {sent, %{response | body: :too_large}}},
        else: {:cont, {sent, %{response | body: body}}}
    end

    options =
      [
        url: path,
        retry: false,
        redirect: false,
        decode_body: false,
        into: collect,
        receive_timeout: left
      ] ++ request

    case Req.get(options) do
      {:ok, %{body: :too_large}} ->
        {:error, "an answer was too large"}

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
  rescue
    exception -> {:error, "#{inspect(exception.__struct__)} was raised"}
  catch
    kind, _reason -> {:error, "asking it ended with an uncaught #{kind}"}
  end

  # Closing its input stops the server.
  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> true
  end

  defp now, do: System.monotonic_time(:millisecond)
end
