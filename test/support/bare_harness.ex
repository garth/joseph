defmodule Joseph.Harness.Bare do
  @moduledoc """
  A harness adapter for tests with the required callbacks and none of the
  optional ones, as a harness that keeps no log and has no terminal would
  be. It launches nothing.
  """

  @behaviour Joseph.Harness

  import Kernel, except: [send: 2]

  @impl true
  def start(session, _brief, _context), do: {:ok, "bare-" <> session.id}

  @impl true
  def resume(_session, _input, _context), do: :ok

  @impl true
  def send(_session, _input, _opts), do: :ok

  @impl true
  def last_launch(_session), do: :none

  @impl true
  def interrupt(_session), do: :ok

  @impl true
  def stop(_session), do: :ok

  @impl true
  def status(_session), do: :running

  @impl true
  def capabilities, do: %{mcp: true, resume: false, structured_output: false}
end
