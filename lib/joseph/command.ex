defmodule Joseph.Command do
  @moduledoc """
  Runs an external program with a time limit that ends the program itself,
  not just the wait for it.

  `System.cmd/3` has no time limit, and killing the Elixir process that
  waits for it leaves the program running: a port closes its pipes but
  does not end the program. So `run/3` starts the program under GNU
  coreutils `timeout`, which puts the program in a process group of its
  own and, when the time is up, sends `TERM` to that group. `TERM` comes
  first so that git can remove its lock files on the way out.

  `timeout` exits as soon as its direct child has gone, so its own
  `--kill-after` `KILL` never reaches a grandchild that ignores `TERM`.
  After a timeout `run/3` therefore sends `KILL` to the group itself. The
  group's ID is the process ID of `timeout`, which a small `sh` wrapper
  writes as the first line of the output, down the pipe that only the
  server reads, and which is taken off before the output is given back.

  What this ends is the program and whatever is still in its process
  group: a wrapper shell's children, or the `ssh` behind a `git fetch`. A
  process that has left the group (by calling `setsid`, as a daemon does)
  is out of reach and is not stopped.

  The wait for the output is bounded too, at the limit plus the time
  `--kill-after` allows (five seconds, or `:kill_after`) and a second
  more. Ending the program is not always enough to end the output:
  something else can hold the write end of its pipe. A daemon it started may keep it, and a tmux client
  hands its own to the tmux server, which keeps it unread when the
  server is stopped. Past that bound the wait is given up, the group is
  killed and `run/3` gives `:timeout`.

  `timeout` keeps counting if the server stops while the program runs, so
  the `TERM` and its `--kill-after` `KILL` of the program still come. That
  matters with the service's `KillMode = "process"`, which leaves the
  server's children running across a restart. The final `KILL` of the
  group is the server's, and is not sent then.

  The output kept is bounded as well, at 16 MB or `:max_output` bytes. A
  program that writes more is stopped as at a timeout, and the server's
  memory is not spent on what it wrote: a filter or a hook that a task
  planted can write without end.

  Where there is no GNU `timeout` (it is in coreutils, which the NixOS
  module puts on the service's path; busybox's does not take
  `--kill-after`), the wait still ends at the limit but the program is
  left running, as before, and a warning is logged once.
  """

  require Logger

  @kill_after_ms 5_000
  @max_output 16_000_000
  @output_grace_ms 1_000

  @typedoc "What `run/3` gives back."
  @type result :: {Collectable.t(), non_neg_integer()} | :timeout

  @doc """
  Runs `program` with `args`, as `System.cmd/3` does, for at most
  `:timeout` milliseconds.

  Returns `{output, exit_status}` when the program ends by itself, and
  `:timeout` when it was stopped at the limit. The two cannot be mistaken
  for each other in a `case`, whatever order the clauses are in. Like
  `System.cmd/3`, it raises `ErlangError` in the caller when the program
  cannot be started.

  Options are `:timeout` (milliseconds, required), `:kill_after` (how many
  milliseconds after the `TERM` the `KILL` comes, 5,000 by default; less
  for a program that has nothing to tidy up and a caller that cannot
  wait), `:max_output` (the most bytes of output kept, 16,000,000 by
  default: past it the program is stopped and the result is
  `{output, 1}`, with the output cut at the limit), `:guard` (`false`
  skips `timeout` and takes the fallback, which the tests of that path
  use) and any option `System.cmd/3` takes but `:into`, such as `:cd`,
  `:env` and `:stderr_to_stdout`.

  The program runs without the server's own environment variables
  (`Joseph.ServerEnv`), except any that `:env` names.
  """
  @spec run(String.t(), [String.t()], keyword()) :: result()
  def run(program, args, opts) when is_binary(program) and is_list(args) do
    {timeout, opts} = Keyword.pop!(opts, :timeout)
    {kill_after, opts} = Keyword.pop(opts, :kill_after, @kill_after_ms)
    {guard?, opts} = Keyword.pop(opts, :guard, true)
    {max_output, opts} = Keyword.pop(opts, :max_output, @max_output)
    # Not the server's secrets or settings: these commands have no use for
    # them, and some work on files that a task can write to.
    opts = Keyword.update(opts, :env, Joseph.ServerEnv.child(), &Joseph.ServerEnv.child/1)

    case if(guard?, do: timeout_program()) do
      nil ->
        opts = Keyword.put(opts, :into, Joseph.Command.Output.new(max_output))
        run_unguarded(program, args, timeout, opts)

      guard ->
        ref = make_ref()
        output = Joseph.Command.Output.new(max_output, header: {self(), ref})
        run_guarded(guard, program, args, {timeout, kill_after}, ref, [into: output] ++ opts)
    end
  end

  defp run_guarded(guard, program, args, {timeout, kill_after}, ref, opts) do
    # `timeout` is given the path System.cmd/3 would use, and the same
    # error when there is none.
    path = System.find_executable(program) || raise ErlangError, original: :enoent

    # `exec` keeps the shell's process ID for `timeout`, and `timeout`
    # makes itself the leader of a group of that ID.
    limit = [
      "-c",
      ~s(echo $$; exec "$@"),
      "sh",
      guard,
      "--kill-after=#{seconds(kill_after)}",
      seconds(timeout),
      path | args
    ]

    started = System.monotonic_time(:millisecond)

    try do
      case cmd_within("sh", limit, opts, timeout + kill_after + @output_grace_ms) do
        # `timeout` exits with 124 when it stopped the program with TERM,
        # and the program's own 128 + 9 when KILL was needed. A program can
        # exit with either code by itself, so the clock decides.
        {output, status} when status in [124, 137] ->
          if System.monotonic_time(:millisecond) - started >= timeout do
            kill_group(ref)
            :timeout
          else
            {output, status}
          end

        :timeout ->
          kill_group(ref)
          :timeout

        {:too_large, kept} ->
          kill_group(ref)
          too_large(program, kept)

        result ->
          result
      end
    after
      receive do
        {^ref, _} -> :ok
      after
        0 -> :ok
      end
    end
  end

  defp too_large(program, kept) do
    Logger.warning(
      "#{Path.basename(program)} wrote more than #{byte_size(kept)} bytes, so it was stopped"
    )

    {kept, 1}
  end

  # `System.cmd/3` in a task, given up after `wait` milliseconds. Killing
  # the task closes the port, so nothing is left reading. An error in
  # starting the program is raised in the caller, not in the task that
  # is linked to it.
  defp cmd_within(program, args, opts, wait) do
    task =
      Task.async(fn ->
        try do
          {:done, System.cmd(program, args, opts)}
        rescue
          error in ErlangError -> {:raised, error}
        catch
          {Joseph.Command.Output, kept} -> {:too_large, kept}
        end
      end)

    case Task.yield(task, wait) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:done, result}} -> result
      {:ok, {:too_large, kept}} -> {:too_large, kept}
      {:ok, {:raised, error}} -> raise error
      {:exit, reason} -> exit(reason)
      nil -> :timeout
    end
  end

  # `timeout` has gone, but something that ignored TERM may be left in its
  # group. A group with a member left cannot have its ID given to another,
  # and one with none is simply not found.
  defp kill_group(ref) do
    receive do
      {^ref, pgid} ->
        # The shell's own `kill`, which takes a negative ID for a group.
        # With `-KILL` in place of `-s KILL`, dash refuses the `--`.
        System.cmd("sh", ["-c", ~s(kill -s KILL -- "-$1"), "sh", Integer.to_string(pgid)],
          stderr_to_stdout: true,
          env: Joseph.ServerEnv.child()
        )
    after
      0 -> :ok
    end

    :ok
  end

  # No `timeout`: the wait ends at the limit, the program may not. The
  # program is started inside the task, so a missing one is raised where
  # the caller can rescue it, not in the task that is linked to the caller.
  defp run_unguarded(program, args, timeout, opts) do
    case cmd_within(program, args, opts, timeout) do
      {:too_large, kept} -> too_large(program, kept)
      result -> result
    end
  end

  # Seconds, as `timeout` reads them: it takes fractions.
  defp seconds(ms) when is_integer(ms) and ms > 0,
    do: :erlang.float_to_binary(ms / 1000, decimals: 3) <> "s"

  # The path of a `timeout` that takes `--kill-after`, or `nil`. Probed
  # once and kept, with a warning logged then if there is none.
  defp timeout_program do
    case :persistent_term.get({__MODULE__, :timeout}, :unknown) do
      :unknown ->
        found = probe()
        :persistent_term.put({__MODULE__, :timeout}, found)
        found

      found ->
        found
    end
  end

  defp probe do
    path = System.find_executable("timeout")

    cond do
      is_nil(path) ->
        Logger.warning("No `timeout` program: commands are not stopped when their time is up")
        nil

      gnu?(path) ->
        path

      true ->
        Logger.warning(
          "`timeout` at #{path} is not from coreutils and may not take --kill-after: " <>
            "commands are not stopped when their time is up"
        )

        nil
    end
  end

  # GNU's and uutils' `timeout --version` both name coreutils; busybox's
  # does not know the option.
  defp gnu?(path) do
    case System.cmd(path, ["--version"], stderr_to_stdout: true, env: Joseph.ServerEnv.child()) do
      {output, 0} -> output =~ "coreutils"
      _ -> false
    end
  rescue
    _ -> false
  end
end
