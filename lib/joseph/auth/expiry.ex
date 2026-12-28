defmodule Joseph.Auth.Expiry do
  @moduledoc """
  Revokes the devices that have gone unused for too long
  (`Joseph.Auth.revoke_unused/1`).

  Such a device is refused from the moment its time runs out, whether or
  not this has run. What this adds is what any logout does: the editor
  is restarted, so that a terminal the device left there does not go on
  running, and what waited for its app is deleted.

  When every device is unused none is revoked, and the editor is restarted
  all the same, once: at the first look that finds it so, and not again
  until a device has been in use.

  Each look also restarts the editor if a logout still owes it that
  (`Joseph.Auth.editor_restart_owed?/0`) and the editor is open, as it is
  when what revoked the device was stopped before it could ask.

  It looks every `config :joseph, :device_expiry` milliseconds (an hour;
  `nil`, as in tests, leaves the process out). The first look is that long
  after the server starts, since a machine that has just booted can have
  the wrong time until it hears the right one, and a device revoked by
  mistake has to log in again.
  """

  use GenServer

  require Logger

  alias Joseph.Auth
  alias Joseph.Editor.Guard

  def start_link(every), do: GenServer.start_link(__MODULE__, every, name: __MODULE__)

  @impl true
  def init(every) do
    Process.send_after(self(), :check, every)
    {:ok, %{every: every, all_unused?: false}}
  end

  @impl true
  def handle_info(:check, state) do
    all_unused? =
      try do
        look(state.all_unused?)
      rescue
        error ->
          Logger.error(
            "Logging out unused devices failed: " <>
              Joseph.Failure.describe(:error, error, __STACKTRACE__)
          )

          state.all_unused?
      end

    Process.send_after(self(), :check, state.every)
    {:noreply, %{state | all_unused?: all_unused?}}
  end

  # Whether every device was unused, given whether it was so at the last look.
  defp look(before?) do
    if not Guard.held?() and Auth.editor_restart_owed?(), do: Guard.restart()

    all_unused? = Auth.revoke_unused() == :all_unused
    if all_unused? and not before?, do: Guard.restart()
    all_unused?
  end
end
