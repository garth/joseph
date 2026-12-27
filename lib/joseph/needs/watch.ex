defmodule Joseph.Needs.Watch do
  @moduledoc """
  Runs `Joseph.Needs.check/2` when the server starts and then every
  `config :joseph, :needs_watch` milliseconds (a minute; `nil`, as in
  tests, leaves the process out): rows come back from Later, optional
  questions lapse and Joseph is reminded of old rows. Before each look it
  asks GitHub about the pull requests in the list
  (`Joseph.Needs.pull_requests/3`): those GitHub has not answered about
  yet every time, and all of them every fifth time.
  """

  use GenServer

  require Logger

  def start_link(every), do: GenServer.start_link(__MODULE__, every, name: __MODULE__)

  @impl true
  def init(every), do: {:ok, {every, 0}, {:continue, :check}}

  @impl true
  def handle_continue(:check, state), do: handle_info(:check, state)

  @impl true
  def handle_info(:check, {every, look}) do
    try do
      Joseph.Needs.pull_requests(DateTime.utc_now(), new: rem(look, 5) != 0)
      Joseph.Needs.check()
    catch
      kind, reason ->
        Logger.error(
          "Looking at the Needs you list failed: " <>
            Joseph.Failure.describe(kind, reason, __STACKTRACE__)
        )
    end

    Process.send_after(self(), :check, every)
    {:noreply, {every, look + 1}}
  end
end
