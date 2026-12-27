defmodule Joseph.Needs.Watch do
  @moduledoc """
  Runs `Joseph.Needs.check/2` when the server starts and then every
  `config :joseph, :needs_watch` milliseconds (a minute; `nil`, as in
  tests, leaves the process out): rows come back from Later, optional
  questions lapse and Joseph is reminded of old rows.
  """

  use GenServer

  require Logger

  def start_link(every), do: GenServer.start_link(__MODULE__, every, name: __MODULE__)

  @impl true
  def init(every), do: {:ok, every, {:continue, :check}}

  @impl true
  def handle_continue(:check, every), do: handle_info(:check, every)

  @impl true
  def handle_info(:check, every) do
    try do
      Joseph.Needs.check()
    catch
      kind, reason ->
        Logger.error(
          "Looking at the Needs you list failed: " <>
            Joseph.Failure.describe(kind, reason, __STACKTRACE__)
        )
    end

    Process.send_after(self(), :check, every)
    {:noreply, every}
  end
end
