defmodule Joseph.Topics.Settle do
  @moduledoc """
  Runs `Joseph.Topics.settle/1` every `config :joseph, :topic_settle_check`
  milliseconds (30 seconds; `nil`, as in tests, leaves the process out),
  so that a message from the user that nothing has filed under a topic
  within `Joseph.Topics.grace/0` is filed under the default topic.
  """

  use GenServer

  require Logger

  def start_link(every), do: GenServer.start_link(__MODULE__, every, name: __MODULE__)

  @impl true
  def init(every) do
    Process.send_after(self(), :settle, every)
    {:ok, every}
  end

  @impl true
  def handle_info(:settle, every) do
    try do
      Joseph.Topics.settle()
    rescue
      error ->
        Logger.error(
          "Settling the topics of messages failed: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
        )
    end

    Process.send_after(self(), :settle, every)
    {:noreply, every}
  end
end
