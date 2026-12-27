defmodule Joseph.Workspaces.Sweeper do
  @moduledoc """
  A minute after the server starts, and every `:sweep_interval`
  milliseconds after that, marks removed the workspaces whose directories
  have gone without the server knowing (`Joseph.Workspaces.sweep_missing/0`),
  removes the files of archived sessions whose grace period is over
  (`Joseph.Sessions.Cleanup.sweep/1`), runs `Joseph.Workspaces.sweep/0`, and
  then archives a batch of the tasks that finished long ago
  (`Joseph.Sessions.AutoArchive.sweep/2`), keeping where that stopped for
  the next sweep.
  """

  use GenServer

  # The first sweep comes soon after a start, so that rows left pointing at
  # directories that went while the server was down are put right.
  @first_sweep :timer.minutes(1)

  require Logger

  def start_link(interval), do: GenServer.start_link(__MODULE__, interval, name: __MODULE__)

  @impl true
  def init(interval) do
    schedule(min(interval, @first_sweep))
    {:ok, {interval, nil}}
  end

  @impl true
  def handle_info(:sweep, {interval, cursor}) do
    for workspace <- Joseph.Workspaces.sweep_missing() do
      Logger.notice("Workspace #{workspace.path} was gone: marked it removed")
    end

    # The clean-up logs the sessions whose files it has removed. Those whose
    # grace period it ended may still have them, kept for another task or
    # for work that is not committed.
    Joseph.Sessions.Cleanup.sweep()

    for workspace <- Joseph.Workspaces.sweep() do
      Logger.info("Removed workspace #{workspace.path}")
    end

    # Last, so that a scratch area removed in this sweep no longer holds
    # its task in the list.
    {_archived, cursor} = Joseph.Sessions.AutoArchive.sweep(DateTime.utc_now(), cursor)

    schedule(interval)
    {:noreply, {interval, cursor}}
  end

  defp schedule(interval), do: Process.send_after(self(), :sweep, interval)
end
