defmodule Joseph.Auth.Expiry do
  @moduledoc """
  Revokes the devices that have gone unused for too long
  (`Joseph.Auth.revoke_unused/1`).

  Such a device is refused from the moment its time runs out, whether or
  not this has run. What this adds is what any logout does: the editor
  is restarted, so that a terminal the device left there does not go on
  running, and what waited for its app is deleted.

  It looks every `config :joseph, :device_expiry` milliseconds (an hour;
  `nil`, as in tests, leaves the process out). The first look is that long
  after the server starts, since a machine that has just booted can have
  the wrong time until it hears the right one, and a device revoked by
  mistake has to log in again.
  """

  use GenServer

  require Logger

  def start_link(every), do: GenServer.start_link(__MODULE__, every, name: __MODULE__)

  @impl true
  def init(every) do
    Process.send_after(self(), :check, every)
    {:ok, every}
  end

  @impl true
  def handle_info(:check, every) do
    try do
      Joseph.Auth.revoke_unused()
    rescue
      error ->
        Logger.error(
          "Logging out unused devices failed: " <>
            Joseph.Failure.describe(:error, error, __STACKTRACE__)
        )
    end

    Process.send_after(self(), :check, every)
    {:noreply, every}
  end
end
