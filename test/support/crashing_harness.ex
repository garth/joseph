defmodule Joseph.Harness.Crashing do
  @moduledoc """
  A harness adapter for tests whose `status/1` raises, so that a session
  in it that is `starting` with an agent, or `running`, crashes its
  process each time the process recovers it. It launches nothing.
  `stop/1` tells the test process that registered it with `observe/0`.
  """

  @behaviour Joseph.Harness

  import Kernel, except: [send: 2]

  def observe do
    Application.put_env(:joseph, __MODULE__, observer: self())
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:joseph, __MODULE__) end)
  end

  @impl true
  def start(session, _brief, _context), do: {:ok, "crashing-" <> session.id}

  @impl true
  def resume(_session, _input, _context), do: :ok

  @impl true
  def send(_session, _input), do: :ok

  @impl true
  def interrupt(_session), do: :ok

  @impl true
  def stop(session) do
    if observer = Application.get_env(:joseph, __MODULE__, [])[:observer] do
      Kernel.send(observer, {:harness_stopped, session.id})
    end

    :ok
  end

  @impl true
  def status(_session), do: raise("the harness is poisoned")

  @impl true
  def capabilities, do: %{mcp: true, resume: false, structured_output: false}
end
