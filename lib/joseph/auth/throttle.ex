defmodule Joseph.Auth.Throttle do
  @moduledoc """
  Slows down guesses at the password. After five wrong passwords in a row
  nobody can try again for 30 seconds, and each further wrong one doubles
  the wait, up to an hour. A right password clears the count.

  There is one user, so one count covers every caller. The count is kept
  in memory and starts again with the server.
  """

  use Agent

  @free_attempts 5
  @first_wait 30
  @longest_wait 3600

  def start_link(_opts), do: Agent.start_link(fn -> {0, nil} end, name: __MODULE__)

  @doc "`:ok`, or `{:wait, seconds}` while attempts are held off."
  def check(now \\ DateTime.utc_now()) do
    Agent.get(__MODULE__, fn
      {_failures, nil} ->
        :ok

      {_failures, until} ->
        case DateTime.diff(until, now) do
          seconds when seconds > 0 -> {:wait, seconds}
          _ -> :ok
        end
    end)
  end

  def failed(now \\ DateTime.utc_now()) do
    Agent.update(__MODULE__, fn {failures, _until} ->
      failures = failures + 1

      if failures >= @free_attempts do
        wait = min(@first_wait * Integer.pow(2, failures - @free_attempts), @longest_wait)
        {failures, DateTime.add(now, wait)}
      else
        {failures, nil}
      end
    end)
  end

  def succeeded, do: Agent.update(__MODULE__, fn _ -> {0, nil} end)
end
