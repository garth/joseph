defmodule Joseph.Tasks.Endings.Watch do
  @moduledoc """
  Runs `Joseph.Tasks.Endings.check/1` when the server starts and then
  every `config :joseph, :endings_watch` milliseconds (half a minute;
  `nil`, as in tests, leaves the process out), for the sessions whose end
  a crash, a timeout or a restart left half done. A problem is logged when
  it first comes up and not again while it stays the same.
  """

  use GenServer

  require Logger

  alias Joseph.Failure

  def start_link(every), do: GenServer.start_link(__MODULE__, every, name: __MODULE__)

  @impl true
  def init(every), do: {:ok, %{every: every, seen: %{}}, {:continue, :check}}

  @impl true
  def handle_continue(:check, state), do: check(state)

  @impl true
  def handle_info(:check, state), do: check(state)

  defp check(state) do
    seen =
      try do
        Joseph.Tasks.Endings.check(state.seen)
      catch
        kind, reason ->
          Logger.error(
            "Settling the ends of closed tasks failed: " <>
              Failure.describe(kind, reason, __STACKTRACE__)
          )

          state.seen
      end

    Process.send_after(self(), :check, state.every)
    {:noreply, %{state | seen: seen}}
  end
end
