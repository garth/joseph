defmodule Joseph.Subscriptions.Courier do
  @moduledoc """
  Gives the browsers the notifications subscriptions sent
  (`Joseph.Subscriptions.Sent`), through their push services
  (`Joseph.Push.to_browsers/2`).

  The dispatcher writes the Android apps' part itself, at once, since
  that is a row in their outbox; a push service can take seconds to
  answer, or need trying again, so the browsers' part is done here, away
  from the dispatcher. One process goes through the rows the browsers
  have not been given, oldest first and one at a time, so that a newer
  state never reaches a browser before an older one with the same tag.
  Each row is marked when its push services have been tried, whatever
  they answered, so a row is tried once (with the retries below) and
  never for ever.

  It looks at once when it starts, so what a restart interrupted is
  given out, and again whenever it is woken (`wake/1`). If the work
  fails, the database being unable to answer for one, it looks again
  after `:retry_after` milliseconds.

  Options: `:name`; `:send`, a function given each notification (tests;
  by default the push services, with retries); `:retry_after` (default
  30 s).
  """

  use GenServer

  require Logger

  alias Joseph.Subscriptions.Sent

  # A UPS alert is worth trying again for a few minutes.
  @retries [2_000, 10_000, 30_000]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Says there may be rows to give out. Does nothing when the courier is not running."
  def wake(server \\ __MODULE__) do
    GenServer.cast(server, :wake)
  end

  @impl true
  def init(opts) do
    state = %{
      send: Keyword.get(opts, :send, &Joseph.Push.to_browsers(&1, retries: @retries)),
      retry_after: Keyword.get(opts, :retry_after, 30_000),
      worker: nil,
      again: false
    }

    {:ok, work(state)}
  end

  @impl true
  def handle_cast(:wake, state), do: {:noreply, work(state)}

  @impl true
  def handle_info(:wake, state), do: {:noreply, work(state)}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{worker: ref} = state) do
    state = %{state | worker: nil}

    cond do
      reason != :normal ->
        Logger.warning(
          "Subscriptions could not give the browsers a notification; trying again in " <>
            "#{div(state.retry_after, 1000)} s"
        )

        Process.send_after(self(), :wake, state.retry_after)
        {:noreply, state}

      state.again ->
        {:noreply, work(%{state | again: false})}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp work(%{worker: nil} = state) do
    send = state.send
    {_pid, ref} = spawn_monitor(fn -> run(send) end)
    %{state | worker: ref, again: false}
  end

  defp work(state), do: %{state | again: true}

  # An error ends the worker quietly, with only its kind logged: a crash
  # report could print the notification.
  defp run(send) do
    give_out(send)
  rescue
    error ->
      Logger.warning("Subscriptions' courier stopped (#{inspect(error.__struct__)})")
      exit(:failed)
  end

  defp give_out(send) do
    case Sent.next_for_browsers() do
      nil ->
        :ok

      sent ->
        send.(Sent.notification(sent))
        Sent.mark(sent, :browsers_at)
        give_out(send)
    end
  end
end
