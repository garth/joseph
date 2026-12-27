defmodule Joseph.Needs.Watch do
  @moduledoc """
  Looks at the Needs you list when the server starts and then every
  `config :joseph, :needs_watch` milliseconds, which is a minute unless
  it is set. With `nil`, as in tests, the process does not start. Each
  look runs `Joseph.Needs.check/2`: rows come back from Later, optional
  questions lapse and Joseph is reminded of old rows. After it, so that a
  slow answer holds none of that up, GitHub is asked about the pull
  requests in the list (`Joseph.Needs.pull_requests/3`): those it has not
  answered about yet every time, and all of them every fifth time.
  """

  use GenServer

  require Logger

  @doc "Starts the watch. `every: milliseconds` takes the place of the setting."
  def start_link(opts \\ []) do
    every =
      Keyword.get_lazy(opts, :every, fn -> Application.get_env(:joseph, :needs_watch, 60_000) end)

    GenServer.start_link(__MODULE__, every, name: __MODULE__)
  end

  @impl true
  def init(nil), do: :ignore
  def init(every), do: {:ok, {every, 0}, {:continue, :check}}

  @impl true
  def handle_continue(:check, state), do: handle_info(:check, state)

  @impl true
  def handle_info(:check, {every, look}) do
    try do
      Joseph.Needs.check()
      Joseph.Needs.pull_requests(DateTime.utc_now(), new: rem(look, 5) != 0)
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
