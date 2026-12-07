defmodule Joseph.Sessions.Boot do
  @moduledoc """
  Restarts the processes of active sessions when the application boots.
  """

  use Task, restart: :temporary

  require Logger

  def start_link(_arg), do: Task.start_link(__MODULE__, :run, [])

  def run do
    Joseph.Sessions.resume_active()
  rescue
    # A database that has not been migrated yet should not stop the boot.
    error -> Logger.warning("Could not resume sessions: #{Exception.message(error)}")
  end
end
