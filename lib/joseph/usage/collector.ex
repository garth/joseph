defmodule Joseph.Usage.Collector do
  @moduledoc """
  Reads the usage sources on a timer and hands each answer to
  `Joseph.Usage`: Claude Code's status line files every `:interval` (a
  minute), Anthropic's usage endpoint every `:claude_api_every` (never
  less than 15 minutes, and later when it answers 429 with a longer
  Retry-After), Codex's app server every `:codex_every` (five minutes),
  and prunes old samples every hour.

  Each source is asked from this one process, so there is never more than
  one request to a source at a time.
  """

  use GenServer

  alias Joseph.Usage
  alias Joseph.Usage.{ClaudeApi, ClaudeCode, Codex}
  alias Joseph.Usage.Codex.AppServer

  @claude_api_floor :timer.minutes(15)
  @prune_every :timer.hours(1)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    send(self(), :claude)
    Process.send_after(self(), :claude_api, :timer.seconds(10))
    Process.send_after(self(), :codex, :timer.seconds(5))
    Process.send_after(self(), :prune, :timer.minutes(1))

    {:ok,
     %{
       interval: Keyword.get(opts, :interval, :timer.minutes(1)),
       claude_api_every:
         max(Keyword.get(opts, :claude_api_every, @claude_api_floor), @claude_api_floor),
       codex_every: Keyword.get(opts, :codex_every, :timer.minutes(5)),
       app_server: Keyword.get(opts, :app_server)
     }}
  end

  @impl true
  def handle_info(:claude, state) do
    collect_status_lines()
    Process.send_after(self(), :claude, state.interval)
    {:noreply, state}
  end

  def handle_info(:claude_api, state) do
    wait =
      case collect_claude_api() do
        {:error, {:rate_limited, seconds}} -> max(state.claude_api_every, :timer.seconds(seconds))
        _ -> state.claude_api_every
      end

    Process.send_after(self(), :claude_api, min(wait, :timer.hours(6)))
    {:noreply, state}
  end

  def handle_info(:codex, state) do
    if state.app_server, do: collect_codex(state.app_server)
    Process.send_after(self(), :codex, state.codex_every)
    {:noreply, state}
  end

  def handle_info(:prune, state) do
    Usage.prune()
    Process.send_after(self(), :prune, @prune_every)
    {:noreply, state}
  end

  @doc "Reads the newest status line file under `runtime`."
  def collect_status_lines(runtime \\ Joseph.Paths.get(:runtime)) do
    handle("claude-code", "status_line", fn -> ClaudeCode.read_status_lines(runtime) end)
  end

  @doc "Asks Anthropic's usage endpoint. Options as `ClaudeApi.fetch/1`."
  def collect_claude_api(opts \\ []) do
    handle("claude-code", "usage_api", fn -> ClaudeApi.fetch(opts) end)
  end

  @doc "Asks Codex's app server, `server`."
  def collect_codex(server \\ AppServer) do
    handle("codex", "app_server", fn ->
      with {:ok, answer} <- AppServer.read(server),
           do: Codex.rate_limits(answer, DateTime.utc_now())
    end)
  end

  # A source that raises is an error like any other, known by the
  # exception's name alone, so nothing it held is logged or stored.
  defp handle(harness, source, read) do
    result =
      try do
        read.()
      rescue
        _ -> {:error, :crashed}
      end

    case result do
      {:ok, reading} -> Usage.record(reading)
      :none -> :ok
      {:error, kind} -> Usage.record_error(harness, source, error_kind(kind))
    end

    result
  end

  defp error_kind({:status, code}) when is_integer(code), do: "status #{code}"
  defp error_kind({kind, _detail}) when is_atom(kind), do: kind
  defp error_kind(kind) when is_atom(kind), do: kind
  defp error_kind(_kind), do: :unknown
end
