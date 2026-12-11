defmodule Joseph.Usage.Collector do
  @moduledoc """
  Reads the usage sources on a timer and hands each answer to
  `Joseph.Usage`: Claude Code's status line files every `:interval` (a
  minute), Anthropic's usage endpoint every `:claude_api_every` (never
  less than 15 minutes, and later when it answers 429 with a longer
  Retry-After), Codex's app server every `:codex_every` (five minutes),
  and prunes old samples every hour.

  The earliest time the endpoint may be asked again is written to the
  harness's row before each request (`Joseph.Usage.put_not_before/3`), so
  a restart of this process or of the server keeps to the floor and to
  Retry-After. Anything that goes wrong while a reading is recorded, such
  as a busy database, is logged by the exception's name and passed over,
  so it cannot bring this process down and set the timers back.

  Each source is asked from this one process, one request at a time.
  Codex is asked in a task of its own, so that an app server that hangs
  holds up neither Claude's sources nor the next poll; a poll that comes
  while the last is still out is skipped.
  """

  use GenServer

  require Logger

  alias Joseph.Usage
  alias Joseph.Usage.{ClaudeApi, ClaudeCode, Codex}
  alias Joseph.Usage.Codex.AppServer

  @claude_api_floor :timer.minutes(15)
  @claude_api_first :timer.seconds(10)
  @longest_wait :timer.hours(6)
  @prune_every :timer.hours(1)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    every = max(Keyword.get(opts, :claude_api_every, @claude_api_floor), @claude_api_floor)

    send(self(), :claude)
    Process.send_after(self(), :claude_api, first_api_poll(every))
    Process.send_after(self(), :codex, :timer.seconds(5))
    Process.send_after(self(), :prune, :timer.minutes(1))

    {:ok,
     %{
       interval: Keyword.get(opts, :interval, :timer.minutes(1)),
       claude_api_every: every,
       codex_every: Keyword.get(opts, :codex_every, :timer.minutes(5)),
       app_server: Keyword.get(opts, :app_server),
       codex_task: nil
     }}
  end

  @doc """
  Milliseconds until the endpoint may first be asked after a start: the
  time kept in the database, or ten seconds. When the database cannot be
  read, the whole floor, so a restart never asks early.
  """
  def first_api_poll(every \\ @claude_api_floor, now \\ DateTime.utc_now()) do
    case safely(fn -> Usage.not_before("claude-code", "usage_api") end) do
      {:ok, %DateTime{} = at} ->
        at |> DateTime.diff(now, :millisecond) |> max(@claude_api_first) |> min(@longest_wait)

      {:ok, nil} ->
        @claude_api_first

      :error ->
        every
    end
  end

  @impl true
  def handle_info(:claude, state) do
    collect_status_lines()
    Process.send_after(self(), :claude, state.interval)
    {:noreply, state}
  end

  def handle_info(:claude_api, state) do
    wait = poll_claude_api(state.claude_api_every)
    Process.send_after(self(), :claude_api, wait)
    {:noreply, state}
  end

  def handle_info(:codex, %{codex_task: nil, app_server: server} = state) when server != nil do
    # Monitored, not linked: a poll that fails takes nothing else down.
    {_pid, ref} = spawn_monitor(fn -> collect_codex(server) end)
    Process.send_after(self(), :codex, state.codex_every)
    {:noreply, %{state | codex_task: ref}}
  end

  def handle_info(:codex, state) do
    Process.send_after(self(), :codex, state.codex_every)
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{codex_task: ref} = state),
    do: {:noreply, %{state | codex_task: nil}}

  def handle_info(:prune, state) do
    safely(&Usage.prune/0)
    Process.send_after(self(), :prune, @prune_every)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc """
  Asks the endpoint once, keeping to the floor: the next time allowed is
  written before the request, and moved later after a 429 with a longer
  Retry-After. Returns the milliseconds to wait. Options as
  `ClaudeApi.fetch/1`.
  """
  def poll_claude_api(every \\ @claude_api_floor, opts \\ []) do
    every = max(every, @claude_api_floor)
    hold("usage_api", every)

    case collect_claude_api(opts) do
      {:error, {:rate_limited, seconds}} when seconds * 1000 > every ->
        wait = min(:timer.seconds(seconds), @longest_wait)
        hold("usage_api", wait)
        wait

      _ ->
        every
    end
  end

  defp hold(source, wait) do
    at = DateTime.add(DateTime.utc_now(), wait, :millisecond)
    safely(fn -> Usage.put_not_before("claude-code", source, at) end)
  end

  @doc "Reads the newest status line file under `runtime`."
  def collect_status_lines(runtime \\ Joseph.Paths.get(:runtime)) do
    collect("claude-code", "status_line", fn -> ClaudeCode.read_status_lines(runtime) end)
  end

  @doc "Asks Anthropic's usage endpoint. Options as `ClaudeApi.fetch/1`."
  def collect_claude_api(opts \\ []) do
    collect("claude-code", "usage_api", fn -> ClaudeApi.fetch(opts) end)
  end

  @doc "Asks Codex's app server, `server`."
  def collect_codex(server \\ AppServer) do
    collect("codex", "app_server", fn ->
      with {:ok, answer} <- AppServer.read(server),
           do: Codex.rate_limits(answer, DateTime.utc_now())
    end)
  end

  @doc false
  # A source that raises is an error like any other, known by the
  # exception's name alone, so nothing it held is logged or stored. Public
  # for the tests.
  def collect(harness, source, read) do
    result =
      try do
        read.()
      rescue
        _ -> {:error, :crashed}
      end

    safely(fn ->
      case result do
        {:ok, reading} -> Usage.record(reading)
        :none -> :ok
        {:error, kind} -> Usage.record_error(harness, source, error_kind(kind))
      end
    end)

    result
  end

  # Runs `fun`, and logs anything it raises or exits with by its kind and
  # the exception's name alone.
  defp safely(fun) do
    {:ok, fun.()}
  rescue
    exception ->
      Logger.warning("Usage could not be recorded (#{inspect(exception.__struct__)})")
      :error
  catch
    kind, _reason ->
      Logger.warning("Usage could not be recorded (#{kind})")
      :error
  end

  defp error_kind({:status, code}) when is_integer(code), do: "status #{code}"
  defp error_kind({kind, _detail}) when is_atom(kind), do: kind
  defp error_kind(kind) when is_atom(kind), do: kind
  defp error_kind(_kind), do: :unknown
end
