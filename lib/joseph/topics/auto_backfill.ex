defmodule Joseph.Topics.AutoBackfill do
  @moduledoc """
  Runs `Joseph.Topics.Backfill.run/1` every `config :joseph,
  :topic_backfill, check:` milliseconds (a minute; `nil`, as in tests,
  leaves the process out), so that the conversation in use is sorted into
  topics without anyone asking.
  """

  use GenServer

  require Logger

  def start_link(every), do: GenServer.start_link(__MODULE__, every, name: __MODULE__)

  @impl true
  def init(every) do
    Process.send_after(self(), :run, every)
    {:ok, every}
  end

  @impl true
  def handle_info(:run, every) do
    try do
      case Joseph.Topics.Backfill.run() do
        {:error, reason} ->
          Logger.warning("Sorting into topics failed: #{Joseph.Failure.name(reason)}")

        _ ->
          :ok
      end
    rescue
      error ->
        Logger.error(
          "Sorting into topics failed: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
        )
    end

    Process.send_after(self(), :run, every)
    {:noreply, every}
  end
end
