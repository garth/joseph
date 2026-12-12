defmodule Joseph.Workspaces.Sweeper do
  @moduledoc """
  Every `:sweep_interval` milliseconds, removes the files of archived
  sessions whose grace period is over (`Joseph.Sessions.Cleanup.sweep/1`),
  then runs `Joseph.Workspaces.sweep/0`.
  """

  use GenServer

  require Logger

  def start_link(interval), do: GenServer.start_link(__MODULE__, interval, name: __MODULE__)

  @impl true
  def init(interval) do
    schedule(interval)
    {:ok, interval}
  end

  @impl true
  def handle_info(:sweep, interval) do
    # The clean-up logs the sessions whose files it has removed. Those whose
    # grace period it ended may still have them, kept for another task or
    # for work that is not committed.
    Joseph.Sessions.Cleanup.sweep()

    for workspace <- Joseph.Workspaces.sweep() do
      Logger.info("Removed workspace #{workspace.path}")
    end

    schedule(interval)
    {:noreply, interval}
  end

  defp schedule(interval), do: Process.send_after(self(), :sweep, interval)
end
