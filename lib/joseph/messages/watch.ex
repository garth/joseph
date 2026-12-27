defmodule Joseph.Messages.Watch do
  @moduledoc """
  Runs `Joseph.Messages.check/1` every `config :joseph, :messages_watch`
  milliseconds (a minute; `nil`, as in tests, leaves the process out):
  links of tasks that have closed are ended, and Joseph gets the
  `peer_no_reply`, `chain_still_paused` and `task_long_running` reports.
  Tasks whose wait for something is over (`Joseph.Tasks.check_waits/1`)
  are told to look again, and one that has waited for a day in all is
  reported (`task_still_waiting`).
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
    # An exit, from a call that timed out, is caught as well as an error,
    # so that the watch keeps its timer.
    try do
      Joseph.Messages.check()
    catch
      kind, reason ->
        Logger.error(
          "Checking the links between tasks failed: " <>
            Joseph.Failure.describe(kind, reason, __STACKTRACE__)
        )
    end

    Process.send_after(self(), :check, every)
    {:noreply, every}
  end
end
