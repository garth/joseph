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

  @doc """
  A path for a Unix socket of the test's own. The path of a socket can be
  no longer than 107 bytes, so a long temporary directory is passed over
  for `/tmp`. The name has the number of the operating system's process
  in it, so that two runs of the tests at once do not share a socket.
  """
  def socket_path do
    name = "joseph-#{System.pid()}-#{System.unique_integer([:positive])}.sock"
    path = Path.join(System.tmp_dir!(), name)
    if byte_size(path) > 100, do: Path.join("/tmp", name), else: path
  end

  @doc """
  Waits until the shell a test started in the session's terminal has
  printed its prompt, which is a `$`.
  """
  def wait_for_prompt(session, tries \\ 500) do
    case Joseph.Harness.Tmux.capture(session) do
      {:ok, screen} when tries == 0 ->
        ExUnit.Assertions.flunk("the shell never showed its prompt: #{inspect(screen)}")

      {:ok, screen} ->
        unless screen =~ "$" do
          Process.sleep(20)
          wait_for_prompt(session, tries - 1)
        end

      {:error, reason} ->
        ExUnit.Assertions.flunk("the terminal cannot be read: #{inspect(reason)}")
    end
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
