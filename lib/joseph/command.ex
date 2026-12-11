defmodule Joseph.Command do
  @moduledoc """
  Runs an external program with a time limit that ends the program itself,
  not just the wait for it.

  `System.cmd/3` has no time limit, and killing the Elixir process that
  waits for it leaves the program running: a port closes its pipes but
  does not end the program. So `run/3` starts the program under coreutils
  `timeout`, which puts the program in a process group of its own and,
  when the time is up, sends `TERM` to the whole group and `KILL` a few
  seconds later to whatever is left. Children the program started (a
  wrapper shell's, or the `ssh` behind a `git fetch`) end with it. `TERM`
  comes first so that git can remove its lock files on the way out.

  The limit holds even if the server stops while the program runs, since
  `timeout` keeps counting on its own. That matters with the service's
  `KillMode = "process"`, which leaves the server's children running
  across a restart.

  Where there is no `timeout` (it is in coreutils, which the NixOS module
  puts on the service's path), the wait still ends at the limit but the
  program is left running, as before, and a warning is logged.
  """

  require Logger

  @kill_after_seconds 5

  @typedoc "What `run/3` gives back."
  @type result :: {Collectable.t(), non_neg_integer()} | :timeout

  @doc """
  Runs `program` with `args`, as `System.cmd/3` does, for at most
  `:timeout` milliseconds.

  Returns `{output, exit_status}` when the program ends by itself, and
  `:timeout` when it was stopped at the limit. The two cannot be mistaken
  for each other in a `case`, whatever order the clauses are in. Like
  `System.cmd/3`, it raises `ErlangError` when the program cannot be
  started.

  Options are `:timeout` (milliseconds, required) and any option
  `System.cmd/3` takes, such as `:cd`, `:env` and `:stderr_to_stdout`.
  """
  @spec run(String.t(), [String.t()], keyword()) :: result()
  def run(program, args, opts) when is_binary(program) and is_list(args) do
    {timeout, opts} = Keyword.pop!(opts, :timeout)

    case timeout_program() do
      nil -> run_unguarded(program, args, timeout, opts)
      guard -> run_guarded(guard, program, args, timeout, opts)
    end
  end

  defp run_guarded(guard, program, args, timeout, opts) do
    # `timeout` is given the path System.cmd/3 would use, and the same
    # error when there is none.
    path = System.find_executable(program) || raise ErlangError, original: :enoent
    limit = ["--kill-after=#{@kill_after_seconds}s", seconds(timeout), path | args]
    started = System.monotonic_time(:millisecond)

    case System.cmd(guard, limit, opts) do
      # `timeout` exits with 124 when it stopped the program with TERM,
      # and the program's own 128 + 9 when KILL was needed. A program can
      # exit with either code by itself, so the clock decides.
      {output, status} when status in [124, 137] ->
        if System.monotonic_time(:millisecond) - started >= timeout,
          do: :timeout,
          else: {output, status}

      result ->
        result
    end
  end

  defp run_unguarded(program, args, timeout, opts) do
    Logger.warning("No `timeout` program: #{program} is not stopped when its time is up")
    task = Task.async(fn -> System.cmd(program, args, opts) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> exit(reason)
      nil -> :timeout
    end
  end

  # Seconds, as `timeout` reads them: it takes fractions.
  defp seconds(ms) when is_integer(ms) and ms > 0,
    do: :erlang.float_to_binary(ms / 1000, decimals: 3) <> "s"

  defp timeout_program do
    case :persistent_term.get({__MODULE__, :timeout}, :unknown) do
      :unknown ->
        found = System.find_executable("timeout")
        :persistent_term.put({__MODULE__, :timeout}, found)
        found

      found ->
        found
    end
  end
end
