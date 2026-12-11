defmodule Joseph.Sessions.Boot do
  @moduledoc """
  Starts Joseph when the application boots and the web server is being
  served. A console or a one-off script does not launch one. `config
  :joseph, :coordinator, autostart: false` turns it off altogether.

  It runs once. The processes of the open sessions are started by
  `Joseph.Sessions.Resumer`, which runs again whenever the session
  supervisor has been restarted; see `Joseph.Sessions.Tree`.
  """

  use Task, restart: :temporary

  require Logger

  def start_link(_arg), do: Task.start_link(__MODULE__, :run, [])

  def run do
    if start_coordinator?() do
      case Joseph.Coordinator.ensure_started() do
        {:ok, _session} -> :ok
        {:error, reason} -> Logger.warning("Joseph's agent not started: #{inspect(reason)}")
      end
    end

    backfill_in_use()
  rescue
    # A database that has not been migrated yet should not stop the boot.
    error -> Logger.warning("Could not start Joseph's agent: #{Exception.message(error)}")
  end

  # Sessions that closed before their model and effort were recorded get
  # them now, where the harness still knows. It comes last and on its own,
  # so that nothing it meets keeps Joseph from starting.
  defp backfill_in_use do
    case Joseph.Sessions.backfill_in_use() do
      0 -> :ok
      count -> Logger.info("Recorded the model and effort of #{count} closed sessions")
    end
  rescue
    error -> Logger.warning("Could not record models in use: #{Exception.message(error)}")
  catch
    :exit, reason -> Logger.warning("Could not record models in use: #{inspect(reason)}")
  end

  defp start_coordinator? do
    serving? =
      Application.get_env(:phoenix, :serve_endpoints, false) or
        Application.get_env(:joseph, JosephWeb.Endpoint, [])[:server] == true

    serving? and Application.get_env(:joseph, :coordinator, [])[:autostart] != false
  end
end
