defmodule Joseph.SessionHelpers do
  @moduledoc """
  Helpers for tests that start session processes.
  """

  import ExUnit.Callbacks

  alias Joseph.Sessions

  @doc """
  Stops every session process when the test ends. Call it from `setup`, so
  that it runs before the sandbox owner stops and no process outlives its
  database connection.
  """
  def stop_sessions_on_exit do
    on_exit(&stop_sessions/0)
    :ok
  end

  def stop_sessions do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Joseph.Sessions.Supervisor) do
      DynamicSupervisor.terminate_child(Joseph.Sessions.Supervisor, pid)
    end

    # Lets the dispatcher finish what the sessions asked of it while the
    # database connection is still there.
    Joseph.Tasks.Dispatcher.dispatch()

    :ok
  end

  def create_session(attrs \\ %{}) do
    {:ok, session} = Sessions.create_session(Map.merge(%{kind: "worker", name: "task"}, attrs))
    session
  end

  @doc "Creates a session and takes it to `running`, as a started agent would be."
  def running_session(attrs \\ %{}) do
    session = create_session(attrs)
    {:ok, _} = Sessions.set_status(session.id, "starting")
    {:ok, session} = Sessions.set_status(session.id, "running")
    session
  end
end
