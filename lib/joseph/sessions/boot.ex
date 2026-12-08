defmodule Joseph.Sessions.Boot do
  @moduledoc """
  Restarts the processes of active sessions when the application boots,
  and starts the coordinator when the web server is being served. A
  console or a one-off script does not launch one. `config :joseph,
  :coordinator, autostart: false` turns it off altogether.
  """

  use Task, restart: :temporary

  require Logger

  def start_link(_arg), do: Task.start_link(__MODULE__, :run, [])

  def run do
    Joseph.Sessions.resume_active()

    if start_coordinator?() do
      case Joseph.Coordinator.ensure_started() do
        {:ok, _session} -> :ok
        {:error, reason} -> Logger.warning("Coordinator not started: #{inspect(reason)}")
      end
    end
  rescue
    # A database that has not been migrated yet should not stop the boot.
    error -> Logger.warning("Could not resume sessions: #{Exception.message(error)}")
  end

  defp start_coordinator? do
    serving? =
      Application.get_env(:phoenix, :serve_endpoints, false) or
        Application.get_env(:joseph, JosephWeb.Endpoint, [])[:server] == true

    serving? and Application.get_env(:joseph, :coordinator, [])[:autostart] != false
  end
end
