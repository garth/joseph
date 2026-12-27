defmodule Joseph.Harness.Crashing do
  @moduledoc """
  A harness adapter for tests whose `status/1` raises, so that a session
  in it that is `starting` with an agent, or `running`, crashes its
  process each time the process recovers it. It launches nothing.
  `status/1` and `stop/1` tell the test process that registered it with
  `observe/0`. After `hold_stop/0`, `stop/1` waits for `release_stop/1`.
  """

  @behaviour Joseph.Harness

  import Kernel, except: [send: 2]

  def observe do
    Application.put_env(:joseph, __MODULE__, observer: self())
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:joseph, __MODULE__) end)
  end

  @doc "Makes `stop/1` wait until the test releases it."
  def hold_stop do
    Application.put_env(:joseph, __MODULE__, Keyword.put(config(), :hold_stop, true))
  end

  @doc "Lets a `stop/1` that is waiting go on."
  def release_stop(pid), do: Kernel.send(pid, :release_stop)

  defp config, do: Application.get_env(:joseph, __MODULE__, [])

  defp tell(message) do
    if observer = config()[:observer], do: Kernel.send(observer, message)
  end

  @impl true
  def start(session, _brief, _context), do: {:ok, "crashing-" <> session.id}

  @impl true
  def resume(_session, _input, _context), do: :ok

  @impl true
  def send(_session, _input, _opts), do: :ok

  @impl true
  def last_launch(_session), do: :none

  @impl true
  def interrupt(_session), do: :ok

  @impl true
  def stop(session) do
    if config()[:hold_stop] do
      tell({:harness_stopping, session.id, self()})

      receive do
        :release_stop -> :ok
      end
    end

    tell({:harness_stopped, session.id})
    :ok
  end

  @impl true
  def status(session) do
    tell({:status_called, session.id})
    raise "the harness is poisoned"
  end

  @impl true
  def capabilities, do: %{mcp: true, resume: false, structured_output: false}
end
