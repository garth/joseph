defmodule Joseph.Speech.Limiter do
  @moduledoc """
  How much speech may be asked for, by each device and at one time.

  A page asks for one piece at a time, a few ahead of what it plays, so
  ordinary reading stays far below these limits. They are there for a page
  that has gone wrong and for a login in the wrong hands, since making
  speech takes most of the processor's cores for a moment.

    * `:at_once` (4) pieces are made at one time for the whole server, and
      `:per_device` (2) for one device
    * a device may ask for `:requests` (120) pieces and `:chars` (30,000)
      characters in `:window_ms` (a minute)

  Over any of them a request is refused as `:busy`, and the page tries
  again a little later. A place is given back when the piece is made and
  also when the process that took it dies.
  """

  use GenServer

  @limits [at_once: 4, per_device: 2, requests: 120, chars: 30_000, window_ms: 60_000]

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, :ok, opts ++ [name: __MODULE__])

  @doc "Runs `fun` for `device` if the limits allow it, or returns `{:error, :busy}`."
  def run(device, chars, fun) do
    case take(device, chars) do
      {:ok, place} ->
        try do
          fun.()
        after
          GenServer.cast(__MODULE__, {:give_back, place})
        end

      :busy ->
        {:error, :busy}
    end
  end

  defp take(device, chars) do
    GenServer.call(__MODULE__, {:take, device, chars})
  catch
    :exit, _ -> :busy
  end

  @doc "Forgets what was counted. For tests."
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(:ok), do: {:ok, new()}

  # `places` has the device of each piece being made, by the monitor of
  # the process that asked, and `asked` each device's recent requests as
  # `{time, chars}`.
  defp new, do: %{places: %{}, asked: %{}}

  @impl true
  def handle_call({:take, device, chars}, {pid, _tag}, state) do
    limits = Keyword.merge(@limits, Application.get_env(:joseph, __MODULE__, []))
    now = System.monotonic_time(:millisecond)
    asked = recent(state.asked, now - limits[:window_ms])
    mine = Map.get(asked, device, [])

    if map_size(state.places) < limits[:at_once] and
         Enum.count(state.places, fn {_, d} -> d == device end) < limits[:per_device] and
         length(mine) < limits[:requests] and
         Enum.sum_by(mine, &elem(&1, 1)) + chars <= limits[:chars] do
      place = Process.monitor(pid)
      asked = Map.put(asked, device, [{now, chars} | mine])
      {:reply, {:ok, place}, %{places: Map.put(state.places, place, device), asked: asked}}
    else
      {:reply, :busy, %{state | asked: asked}}
    end
  end

  def handle_call(:reset, _from, state) do
    for {place, _} <- state.places, do: Process.demonitor(place, [:flush])
    {:reply, :ok, new()}
  end

  @impl true
  def handle_cast({:give_back, place}, state) do
    Process.demonitor(place, [:flush])
    {:noreply, %{state | places: Map.delete(state.places, place)}}
  end

  @impl true
  def handle_info({:DOWN, place, :process, _pid, _}, state),
    do: {:noreply, %{state | places: Map.delete(state.places, place)}}

  def handle_info(_message, state), do: {:noreply, state}

  defp recent(asked, since) do
    for {device, times} <- asked,
        times = Enum.filter(times, &(elem(&1, 0) > since)),
        times != [],
        into: %{},
        do: {device, times}
  end
end
