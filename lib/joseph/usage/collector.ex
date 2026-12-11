defmodule Joseph.Usage.Collector do
  @moduledoc """
  Reads the usage sources on a timer (`Joseph.Usage.collect/1`).

  The files are read every `:interval` (a minute by default): the status
  line files of the server's agents, Claude Code's usage cache and Codex's
  rollout files. Codex's app server, which is a program to start and a
  request over the network, is asked every `:codex_poll` (ten minutes by
  default), and once more soon after a turn fails on a limit
  (`refresh_soon/0`).

  Both are under `config :joseph, :usage`. With `interval: nil` the
  collector is not started, which is how tests run.
  """

  use GenServer

  @first :timer.seconds(3)
  @soon :timer.seconds(5)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Asks for a reading of every source in a few seconds. Does nothing when the collector is not running."
  def refresh_soon do
    if pid = Process.whereis(__MODULE__), do: send(pid, :soon)
    :ok
  end

  @impl true
  def init(opts) do
    state = %{
      interval: Keyword.fetch!(opts, :interval),
      codex_poll: Keyword.get(opts, :codex_poll, :timer.minutes(10)),
      asked_at: nil,
      soon: false
    }

    Process.send_after(self(), :collect, @first)
    {:ok, state}
  end

  @impl true
  def handle_info(:collect, state) do
    Process.send_after(self(), :collect, state.interval)
    {:noreply, collect(state, due?(state))}
  end

  def handle_info(:soon, %{soon: true} = state), do: {:noreply, state}

  def handle_info(:soon, state) do
    Process.send_after(self(), :collect_all, @soon)
    {:noreply, %{state | soon: true}}
  end

  def handle_info(:collect_all, state), do: {:noreply, collect(%{state | soon: false}, true)}

  def handle_info(_message, state), do: {:noreply, state}

  defp due?(%{asked_at: nil}), do: true

  defp due?(%{asked_at: asked_at, codex_poll: poll}),
    do: System.monotonic_time(:millisecond) - asked_at >= poll

  defp collect(state, app_server?) do
    Joseph.Usage.collect(app_server: app_server?)
    if app_server?, do: %{state | asked_at: System.monotonic_time(:millisecond)}, else: state
  end
end
