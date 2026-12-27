defmodule Joseph.QuickAnswers.Limiter do
  @moduledoc """
  How often the quick lane may go past its sums: `:limit` requests (10)
  in `:window_ms` (ten minutes), for the whole server. Over that, a
  request waits for an unlock like any other.

  The limit is there for whoever holds a locked phone that is not theirs.
  It bounds what the outside services are asked, and how many guesses at
  the server's names the word list can be made to answer
  (`Joseph.QuickAnswers.Names`). Sums, conversions, the time and the date
  do not count: they read nothing and ask nobody.

  The process also owns the table `Joseph.QuickAnswers.Weather` keeps its
  forecasts in.
  """

  use GenServer

  alias Joseph.QuickAnswers

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, :ok, opts ++ [name: __MODULE__])

  @doc "Whether one more request may go on now. Counts it when it may."
  def allow? do
    GenServer.call(__MODULE__, :allow)
  catch
    :exit, _ -> false
  end

  @doc "Forgets the requests counted. For tests."
  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(:ok) do
    QuickAnswers.Weather.table()
    {:ok, []}
  end

  @impl true
  def handle_call(:allow, _from, times) do
    config = QuickAnswers.config()
    now = System.monotonic_time(:millisecond)
    recent = Enum.filter(times, &(now - &1 < config[:window_ms]))

    if length(recent) < config[:limit],
      do: {:reply, true, [now | recent]},
      else: {:reply, false, recent}
  end

  def handle_call(:reset, _from, _times), do: {:reply, :ok, []}
end
