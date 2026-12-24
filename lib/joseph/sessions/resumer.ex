defmodule Joseph.Sessions.Resumer do
  @moduledoc """
  Starts the processes of the open sessions: when the application boots,
  and again whenever the session supervisor has been started again, since
  `Joseph.Sessions.Tree` restarts this process after it.

  The work is done after `init/1` has returned, so that the tree does not
  wait for it. Nothing it meets stops the process: a session that cannot
  be started is logged and passed over, and one whose process then
  crashes is the crash budget's to deal with. So the resumer cannot start
  a crash loop of its own.
  """

  use GenServer

  require Logger

  def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil), do: {:ok, nil, {:continue, :resume}}

  @impl true
  def handle_continue(:resume, state) do
    resume()
    {:noreply, state}
  end

  defp resume do
    case Joseph.Sessions.resume_active() do
      {started, []} ->
        if started > 0, do: Logger.info("Started the processes of #{started} open sessions")

      {started, failed} ->
        Logger.warning(
          "Started the processes of #{started} open sessions; could not start " <>
            Enum.map_join(failed, ", ", fn {id, reason} ->
              "#{id} (#{Joseph.Failure.name(reason)})"
            end)
        )
    end
  rescue
    # A database that has not been migrated yet should not stop the boot.
    error ->
      Logger.warning(
        "Could not resume sessions: #{Joseph.Failure.describe(:error, error, __STACKTRACE__)}"
      )
  catch
    :exit, reason ->
      Logger.warning(
        "Could not resume sessions: #{Joseph.Failure.describe(:exit, reason, __STACKTRACE__)}"
      )
  end
end
