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
    for id <- Joseph.Sessions.Cleanup.sweep() do
      Logger.info("Removed the files of archived session #{id}")
    end

    for workspace <- Joseph.Workspaces.sweep() do
      Logger.info("Removed workspace #{workspace.path}")
    end

    schedule(interval)
    {:noreply, interval}
  end

  defp schedule(interval), do: Process.send_after(self(), :sweep, interval)
end
