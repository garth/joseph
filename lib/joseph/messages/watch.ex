defmodule Joseph.Messages.Watch do
  @moduledoc """
  Runs `Joseph.Messages.check/1` every `config :joseph, :messages_watch`
  milliseconds (a minute; `nil`, as in tests, leaves the process out):
  links of tasks that have closed are ended, and Joseph gets the
  `peer_no_reply`, `chain_still_paused` and `task_long_running` reports.
  Each report has an idempotency key and is written down once sent, so a
  restart sends none of them twice.
  """

  use GenServer

  require Logger

  def start_link(every), do: GenServer.start_link(__MODULE__, every, name: __MODULE__)

  @impl true
  def init(every) do
    Process.send_after(self(), :check, every)
    {:ok, every}
  end

  @impl true
  def handle_info(:check, every) do
    try do
      Joseph.Messages.check()
    rescue
      error ->
        Logger.error("Checking the links between tasks failed: #{Exception.message(error)}")
    end

    Process.send_after(self(), :check, every)
    {:noreply, every}
  end
end
