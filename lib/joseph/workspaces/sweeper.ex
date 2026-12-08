defmodule Joseph.Workspaces.Sweeper do
  @moduledoc """
  Runs `Joseph.Workspaces.sweep/0` every `:sweep_interval` milliseconds.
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
    for workspace <- Joseph.Workspaces.sweep() do
      Logger.info("Removed scratch area #{workspace.path}")
    end

    schedule(interval)
    {:noreply, interval}
  end

  defp schedule(interval), do: Process.send_after(self(), :sweep, interval)
end
