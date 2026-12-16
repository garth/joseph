defmodule Joseph.Workspaces.IconBackfill do
  @moduledoc """
  Looks for the favicons of projects that have no icon yet
  (`Joseph.Workspaces.Icons.backfill/0`): once a little after the server
  starts, so that a repository listed since the last start gets its icon,
  then every `:backfill` milliseconds under `config :joseph,
  :workspace_icons` (an hour), so that a named workspace that gains a
  favicon gets it too. `nil` turns it off, as the tests do.
  """

  use GenServer

  require Logger

  @first 10_000

  def start_link(every), do: GenServer.start_link(__MODULE__, every, name: __MODULE__)

  @impl true
  def init(every) do
    Process.send_after(self(), :backfill, @first)
    {:ok, every}
  end

  @impl true
  def handle_info(:backfill, every) do
    for {kind, name} <- Joseph.Workspaces.Icons.backfill() do
      Logger.info("Found an icon for the #{kind} #{name}")
    end

    Process.send_after(self(), :backfill, every)
    {:noreply, every}
  end
end
