defmodule Joseph.Harness.Tmux do
  @moduledoc """
  Runs agents in tmux sessions on a tmux server of Joseph's own, separate
  from any tmux the user runs. Each Joseph session has one tmux session,
  which ends when the agent's process exits.

  Configuration, under `config :joseph, Joseph.Harness.Tmux`: `:command`
  (the tmux binary), `:socket` (the tmux server's socket name),
  `:timeout` (how many milliseconds a command may take, 2,000 by default),
  `:start_timeout` (the same for the command that starts an agent, 10,000
  by default) and `:launch_wait` (how long an agent's launcher then has to
  show that it ran, 10,000 by default).

  Every command has a time limit, since most of them run inside a
  session's process, and a tmux server that does not answer must not hold
  that up. One that took too long gives `{:error, :timeout}`, which says
  nothing about whether tmux did what was asked: a tmux server that was
  only slow still does it, after the client has gone. `start/3` finds out
  before it goes on. `submit/4` cannot, and says so.
  """

  require Logger

  alias Joseph.Sessions.Session

  # Long enough for an agent's terminal UI to finish taking in a paste
  # before the Enter that submits it.
  @paste_settle_ms 300

  # The limits on a tmux command. The client has nothing to tidy up, so it
  # is killed soon after it was asked to end.
  @timeout_ms 2_000
  @start_timeout_ms 10_000
  @kill_after_ms 250
  @delete_buffer_timeout_ms 30_000
  @delete_buffer_retry_ms 10_000

  @launcher "launch.sh"
  # The options of a sandboxed launch, which hold the session's token.
  @sandbox_args "sandbox.args"
  # The agent's command in a sandboxed launch, which holds the brief.
  @sandbox_agent "sandbox.agent"
  # Where a sandboxed launch says, from inside, how far it has come: a word
  # to a line, `inside` once the shell has become the agent. Before that it
  # has one only when there is something to do before the agent.
  @sandbox_inside "sandbox.inside"
  # Where bubblewrap says how the command it ran ended, as JSON.
  @sandbox_status "sandbox.status"

  # What bubblewrap runs in the sandbox: a shell that first compares each
  # folder of the task's with the one the server checked, by device and
  # inode. The mounts can no longer change, so what passes here is what
  # the agent has. Its arguments are the program that reads them and then
  # each folder with what it has to be.
  #
  # Then it reads the agent's command, which nobody can see on a command
  # line until it is the agent's own, from the file the launcher opened for
  # it (`agent_file/2`), and runs what has to be done before the agent, with
  # word of it before and after (`began`, `done_first`). When that fails the
  # shell ends with a status of its own and there is no agent.
  #
  # After that the shell makes sure the
  # agent's command is there and becomes the agent. A shell cannot say that
  # it has become something else, and an `exec` can still fail, for one
  # when the interpreter a script names is missing. So a process beside it
  # watches its command line, which changes only once the `exec` has
  # worked, and says so on the descriptor the launcher opened for it. While
  # the shell is ending the line reads as empty. Some shells read it a byte
  # at a time and get only its beginning when the shell ends or changes
  # meanwhile, so a changed line counts once it can be read again: after
  # the shell's end it never can. The watcher is the
  # sandbox's own child and not the agent's, and ends when it has spoken.
  # When the `exec` fails the shell ends, and the sandbox and the watcher
  # with it.
  #
  # The launch has until a time of the machine's boot clock, which the
  # server set when it wrote the launcher (`claim!/3`) and gives here
  # after the program that reads the folders, with the boot it is of. The
  # shell neither does what comes before the agent nor becomes the agent
  # once that time is up, or in another boot, and ends with a status of its
  # own. Its clock is read in whole seconds and rounded up, so it gives up
  # no later than a server that counts the same time. With no time given
  # it does not look.
  @unprepared 71
  @too_late 72
  @inside_shell "/bin/sh"
  @inside """
  stat=$1 boot=$2 deadline=$3
  shift 3
  in_time() {
    [ -z "$deadline" ] && return 0
    booted=
    IFS= read -r booted </proc/sys/kernel/random/boot_id
    [ "$booted" = "$boot" ] || return 1
    read -r up rest </proc/uptime || return 1
    [ $(( (${up%%.*} + 1) * 1000 )) -le "$deadline" ]
  }
  while [ $# -gt 0 ]; do
    [ "$("$stat" -c %d:%i -- "$1" 2>/dev/null)" = "$2" ] || {
      echo "joseph: $1 is not the folder that was checked" >&2
      exit 70
    }
    shift 2
  done
  . /proc/self/fd/6
  exec 6<&-
  command -v "$1" >/dev/null 2>&1 || { echo "joseph: $1 is not in the sandbox" >&2; exit 127; }
  late() { echo "joseph: the start ran out of time" >&2; exit #{@too_late}; }
  in_time || late
  began
  prepare "$@" 8>&- || exit #{@unprepared}
  done_first
  in_time || late
  IFS= read -r was </proc/$$/cmdline
  [ -n "$was" ] || { echo "joseph: the agent's start could not be watched" >&2; exit 70; }
  (
    while [ -d "/proc/$$" ]; do
      now=
      IFS= read -r now </proc/$$/cmdline
      if [ -n "$now" ] && [ "$now" != "$was" ]; then
        now=
        IFS= read -r now </proc/$$/cmdline
        [ -z "$now" ] || { echo inside >&8; exit; }
      fi
      sleep 0.02
    done </dev/null >/dev/null 2>&1 &
  )
  exec 8>&-
  exec "$@"
  """

  @doc "The tmux session name for a Joseph session."
  def name(%Session{id: id}), do: "joseph-" <> id

  @doc """
  Starts `argv` in a new detached tmux session, in directory `cwd`, then
  turns off the tmux server's message log (`no_message_log/0`). The agent
  runs whether or not tmux takes that setting.

  Nothing is passed in tmux's own environment options: what goes on
  tmux's command line can be read by anyone on the machine while it runs,
  and tmux keeps a session's variables for anyone who can reach its
  server. An agent's environment goes in its launcher (`launcher/3`).

  A slow tmux may start the agent after its time has run out, or may have
  started it already. That is settled before this returns, by who takes
  the launcher's claim first (`launcher/3`):

    * the launcher has it, so the agent runs, with everything it was
      given: that is `:ok`, the same as a start that answered in time;
    * this function has it, so no agent runs and none can start from this
      launcher any more: that is `{:error, :timeout}`, and the caller may
      start another. What tmux may still make for the first one is a
      shell that ends at once.

  A session of that name that is there already is settled in the same way,
  and is never killed: it is the shell of an earlier start that is about
  to end, or this launcher's own agent.

  For a session in the sandbox the launcher having run is not enough,
  since bubblewrap may still fail: the start is `:ok` only once the
  sandbox has said from inside that it is there (`launcher/4`). One that
  does not is ended and is `{:error, {:sandbox, :not_entered}}`, or
  `{:error, {:sandbox, :not_prepared}}` when what had to be done before the
  agent failed, or `{:error, {:sandbox, :prepare_timeout}}` when that was
  still going on at the end of the wait. `:prepare_wait` in `opts` is how
  many milliseconds more it may take. The launcher is given the same in its
  note, so that a server started in the middle of the wait keeps to it too
  (`last_launch/1`).

  A start that failed leaves neither the launcher nor, for a session in the
  sandbox, the files with its token and its brief.
  """
  def start(%Session{} = session, argv, cwd, opts \\ []) do
    more = Keyword.get(opts, :prepare_wait, 0)

    args =
      ["new-session", "-d", "-s", name(session), "-x", "200", "-y", "50", "-c", cwd] ++ argv

    launcher =
      with [_sh, path] <- argv, @launcher <- Path.basename(path), do: path, else: (_ -> nil)

    case tmux(args, Keyword.get(config(), :start_timeout, @start_timeout_ms)) do
      {:ok, _} when launcher == nil ->
        :ok

      {:ok, _} ->
        launched(session, launcher, more)

      {:error, reason} when launcher == nil ->
        {:error, reason}

      {:error, :timeout} ->
        settle_start(session, launcher, more)

      {:error, {:tmux, "duplicate session" <> _}} ->
        settle_start(session, launcher, more)

      error ->
        case void(Path.dirname(launcher)) do
          # It runs after all, and needs its files until it has read them.
          # Whether it comes to an agent is seen as for any other start.
          {:ran, _note} when session.sandbox ->
            launched(session, launcher, more)

          # A launcher that never ran still holds the environment.
          _ ->
            discard_launch(launcher)
            error
        end
    end
    |> without_message_log()
  end

  # What became of a start that tmux did not answer, or refused because
  # the session was there.
  defp settle_start(session, path, more) do
    case void(Path.dirname(path)) do
      {:ran, _note} ->
        launched(session, path, more)

      :void ->
        discard_launch(path)
        {:error, :timeout}

      # The claim could be neither taken nor found. The launcher cannot
      # take it either, and runs nothing without it.
      _ ->
        discard_launch(path)
        {:error, :launcher_left}
    end
  end

  # How long a launcher has to remove itself once tmux has started it.
  @launch_wait_ms 10_000
  @launch_poll_ms 10
  @no_file [{:error, :enoent}, {:error, :enotdir}]

  # The launcher removes itself as it starts. One still there after the
  # wait has taken its claim or not. If it has, and its shell is there, it
  # is only slow to remove itself and the agent is about to run, or runs:
  # it is left alone. If the claim is still free, nothing has run and the
  # shell is ended, and the caller may try again when there was one. Any
  # other launcher could not remove itself and ran nothing (`launcher/3`),
  # or never could run, and the start has failed; it holds the session's
  # token and is removed. A file that cannot be looked for is not taken to
  # be gone.
  defp launched(session, path, more) do
    wait = launch_wait()

    gone? = within?(fn -> File.lstat(path) in @no_file end, wait, @launch_poll_ms)
    claim = if gone?, do: :gone, else: void(Path.dirname(path))

    case if(gone?, do: :gone, else: {claim, presence(session)}) do
      :gone ->
        entered(session, path, wait + more)

      {{:ran, _note}, presence} when presence != :gone ->
        entered(session, path, wait + more)

      {claim, presence} ->
        end_launch(session, path)

        if claim == :void and presence != :gone do
          {:error, :timeout}
        else
          Logger.error(
            "The launcher of #{name(session)} did not remove itself, so the agent was not started"
          )

          {:error, :launcher_left}
        end
    end
  end

  defp launch_wait, do: Keyword.get(config(), :launch_wait, @launch_wait_ms)

  # How often the terminal is asked whether it is still there while a
  # sandbox is being made.
  @enter_poll_ms 50

  # A launcher that has gone has run the agent, except for a session in
  # the sandbox: that one runs bubblewrap, which may still fail to make
  # the sandbox or to find the agent's command in it. So a sandboxed start
  # counts only once the shell that bubblewrap runs inside has become the
  # agent, which is when it says so in the file the launcher opened
  # (`sandboxed/3`), or once bubblewrap has said that what it ran ended
  # with status 0: an agent can be over before anybody looks, and a shell
  # that did not become the agent never ends that way. A terminal that
  # ends without that started no agent, and neither did one that has not
  # written it by the end of the wait, which is ended. One that was still
  # busy with what comes before the agent is told apart, since there the
  # sandbox itself was made.
  defp entered(%Session{sandbox: true} = session, path, wait) do
    dir = Path.dirname(path)
    within?(fn -> entered?(dir) or presence(session) == :gone end, wait, @enter_poll_ms)

    cond do
      entered?(dir) ->
        :ok

      ended_with?(dir, @unprepared) ->
        end_launch(session, path)

        Logger.error(
          "What has to be done before the agent of #{name(session)} starts in its sandbox " <>
            "failed, so no agent runs"
        )

        {:error, {:sandbox, :not_prepared}}

      preparing?(dir) and presence(session) != :gone ->
        end_launch(session, path)

        Logger.error(
          "What has to be done before the agent of #{name(session)} starts in its sandbox " <>
            "did not end in time, so no agent runs"
        )

        {:error, {:sandbox, :prepare_timeout}}

      true ->
        end_launch(session, path)

        Logger.error(
          "Bubblewrap did not start the agent of #{name(session)} in its sandbox, so no agent runs"
        )

        {:error, {:sandbox, :not_entered}}
    end
  end

  defp entered(_session, _path, _wait), do: :ok

  defp entered?(runtime_dir), do: said(runtime_dir) == "inside" or ended_with?(runtime_dir, 0)

  defp preparing?(runtime_dir), do: said(runtime_dir) == "preparing"

  # The last word from inside the sandbox, or nil.
  defp said(runtime_dir) do
    case File.read(Path.join(runtime_dir, @sandbox_inside)) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> List.last()
      _ -> nil
    end
  end

  # Whether bubblewrap has said that what it ran ended with `status`.
  defp ended_with?(runtime_dir, status) do
    case File.read(Path.join(runtime_dir, @sandbox_status)) do
      {:ok, text} -> text =~ ~r/"exit-code"\s*:\s*#{status}\s*[,}]/
      _ -> false
    end
  end

  # Ends a start that failed: its shell, its claim, and the files that
  # hold the session's token and its brief.
  defp end_launch(session, path) do
    kill_session(session, 2)
    give_up(Path.dirname(path))
    discard_launch(path)
  end

  # The launcher at `path`, and what a sandboxed one has beside it.
  defp discard_launch(path) do
    discard_sandboxed(Path.dirname(path))
    discard(path)
  end

  # A launcher's claim is a file `launch-<id>.waiting`. Whoever renames it
  # has it, and a rename is done by one of them only: the launcher, to
  # `.ran`, before it runs the agent, or the server, to `.void`, when it
  # gives the start up. The ID is each launcher's own, so a shell that is
  # still reading an old launcher cannot take a new one's claim.
  @claim ~r/\Alaunch-[0-9a-f]+\.(waiting|ran|void)\z/

  defp claims(runtime_dir) do
    case File.ls(runtime_dir) do
      {:ok, names} ->
        for name <- names, [_, state] <- [Regex.run(@claim, name)], do: {state, name}

      {:error, _} ->
        []
    end
  end

  # Takes the claim of the last launcher written in `runtime_dir`, unless
  # it has been taken: `:void` when no agent runs from it and none will,
  # `{:ran, note}` when one was started, and `:none` when there is none.
  defp void(runtime_dir) do
    case claims(runtime_dir) do
      [{"waiting", name} | _] ->
        path = Path.join(runtime_dir, name)

        case File.rename(path, String.replace_suffix(path, ".waiting", ".void")) do
          :ok -> :void
          {:error, :enoent} -> void(runtime_dir)
          {:error, reason} -> {:error, reason}
        end

      [{"void", _name} | _] ->
        :void

      [{"ran", name} | _] ->
        {:ran, read_note(Path.join(runtime_dir, name))}

      [] ->
        :none
    end
  end

  # A launcher that took its claim and then ran nothing, since it could not
  # remove itself, started no agent.
  defp give_up(runtime_dir) do
    for {"ran", name} <- claims(runtime_dir) do
      path = Path.join(runtime_dir, name)
      File.rename(path, String.replace_suffix(path, ".ran", ".void"))
    end
  end

  defp read_note(path) do
    with {:ok, data} <- File.read(path), {:ok, %{} = note} <- Jason.decode(data) do
      %{native_session_id: note["native_session_id"], input_seq: note["input_seq"]}
    else
      _ -> %{native_session_id: nil, input_seq: nil}
    end
  end

  # Whether the launcher that ran in `runtime_dir` has had all the time
  # `start/4` gives one to come to its agent: for tmux to answer, for the
  # launcher to go, and for the sandbox and what comes before the agent. The
  # time is counted from when the claim was written. The claim says when by
  # the machine's boot clock, which a change to the wall clock leaves as it
  # is, and until when, as the server that wrote it counted and as the
  # launcher itself keeps to. A claim with no end of its own, from an
  # earlier version, is given the time this server's settings give. A claim
  # from another boot, or one written without the clock, is timed by
  # the file's time, which its renaming leaves as it is; a wall clock that
  # has been set back by more than all that time then says nothing, and the
  # time is taken to be up. With no claim nobody knows.
  defp time_up?(runtime_dir) do
    with [name | _] <- for({"ran", name} <- claims(runtime_dir), do: name),
         path = Path.join(runtime_dir, name),
         {:ok, %File.Stat{mtime: written}} <- File.stat(path, time: :posix) do
      note = claim_note(path)
      allowed = allowed(prepare_wait(note))

      case {note["boot"], note["until"], boot_clock()} do
        {[boot, _then], until, {boot, now}} when is_integer(until) ->
          now > until

        {[boot, then], _until, {boot, now}} when is_integer(then) ->
          now - then > allowed

        _other ->
          # The file's time is in whole seconds.
          abs(System.os_time(:millisecond) - written * 1_000) > allowed + 1_000
      end
    else
      _ -> false
    end
  end

  defp claim_note(path) do
    with {:ok, data} <- File.read(path), {:ok, %{} = note} <- Jason.decode(data) do
      note
    else
      _ -> %{}
    end
  end

  # All the time a start has, with `more` for what comes before the agent.
  defp allowed(more) do
    Keyword.get(config(), :start_timeout, @start_timeout_ms) + 2 * launch_wait() + more
  end

  defp prepare_wait(%{"prepare_wait" => wait}) when is_integer(wait) and wait > 0, do: wait
  defp prepare_wait(%{prepare_wait: wait}) when is_integer(wait) and wait > 0, do: wait
  defp prepare_wait(_note), do: 0

  @doc """
  What became of the last launcher written for the session: `{:ran, note}`
  when it started the agent, with the note it was written with, or `:none`
  when no agent runs from it. One that has not run by now never will, so
  the caller may start another. This is how a server that stopped in the
  middle of a start finds out whether the agent got its brief.

  A session with an agent and no claim at all was started by a server that
  wrote none. That agent is healthy, so it is `{:ran, note}` too, with
  nothing in the note.

  For a session in the sandbox a launcher that ran started the agent only
  if the sandbox said so from inside, as for `start/4`. Without that, a
  terminal that has gone started none (`:none`), and one that is still
  there may yet: `{:error, :sandbox_not_entered}`, to be asked again. That
  lasts as long as `start/4` would have waited, counted from when the
  launcher was written and by the settings of the server that wrote it.
  After that the launch is ended and its files removed as there, and the
  answer is the same `{:error, {:sandbox, reason}}`. The launcher keeps to
  the same time from inside and never becomes the agent after it, so a
  launch that said it got there did so in time.
  """
  def last_launch(%Session{id: id} = session) do
    dir = Path.join(Joseph.Paths.get(:runtime), id)

    case void(dir) do
      {:ran, note} ->
        ran(session, dir, note)

      :none ->
        case presence(session) do
          :alive -> ran(session, dir, %{native_session_id: nil, input_seq: nil})
          :gone -> :none
          error -> error
        end

      _ ->
        :none
    end
  end

  defp ran(%Session{sandbox: true} = session, dir, note) do
    if entered?(dir) do
      {:ran, note}
    else
      case presence(session) do
        :alive ->
          if time_up?(dir) do
            with :ok <- entered(session, Path.join(dir, @launcher), 0), do: {:ran, note}
          else
            {:error, :sandbox_not_entered}
          end

        :gone ->
          give_up(dir)
          :none

        error ->
          error
      end
    end
  end

  defp ran(_session, _dir, note), do: {:ran, note}

  # Removes a file with a session's token in it. In a folder that lets
  # nothing be removed the file can still be emptied, and one that cannot
  # be either is worth an error, since the token stays good for as long as
  # the server's key does.
  defp discard(path) do
    with {:error, reason} = error when error not in @no_file <- File.rm(path),
         {:error, _} <- empty(path) do
      Logger.error(
        "Could not remove #{path} (#{Joseph.Failure.name(reason)}), which holds a session's token: delete it by hand"
      )
    end

    :ok
  end

  # Empties the launcher at `path` and nothing else. Something may have
  # been put at its name since it was written: a link is never followed,
  # and the file opened must be the one looked at, by its device and
  # inode, before it is cut to nothing. Opening for reading and writing
  # does not truncate, as opening for writing alone would.
  defp empty(path) do
    with {:ok, %File.Stat{type: :regular} = seen} <- File.lstat(path),
         {:ok, file} <- :file.open(path, [:read, :write, :raw, :binary]) do
      try do
        with {:ok, info} <- :file.read_file_info(file),
             true <- same_file?(seen, File.Stat.from_record(info)) || {:error, :changed},
             {:ok, 0} <- :file.position(file, 0) do
          :file.truncate(file)
        end
      after
        :file.close(file)
      end
    else
      {:ok, %File.Stat{type: type}} -> {:error, {:not_a_file, type}}
      {:error, _} = error -> error
    end
  end

  defp same_file?(%File.Stat{} = a, %File.Stat{} = b) do
    b.type == :regular and a.inode == b.inode and a.major_device == b.major_device and
      a.minor_device == b.minor_device
  end

  defp within?(done?, wait, poll) do
    cond do
      done?.() ->
        true

      wait <= 0 ->
        false

      true ->
        Process.sleep(poll)
        within?(done?, wait - poll, poll)
    end
  end

  @doc """
  Writes `launch.sh` in `runtime_dir`, which exports `env` and runs
  `argv`, and returns the command that runs it.

  The command goes in a file because tmux refuses one longer than about
  16 kB ("command too long"), and the environment goes there so that the
  session's token is on no command line. Before the exports the script
  removes every variable of the server's own from the environment tmux
  gave it (`Joseph.ServerEnv`), so the agent has the server's secrets
  and settings only where `env` names one. The file can be read by its
  owner alone from the moment it is made, in a folder only the owner may
  enter, and is written beside itself and renamed into place, so a link
  left at its name is replaced, not written through
  (`Joseph.PrivateFile`). The script removes itself once the server's
  variables are gone, so that the `rm` it runs does not get them either
  (the shell goes on reading the file it has open), and the token is not
  left on disk for the agent's life or after it. If it cannot remove
  itself it says so and runs nothing, and `start/3`, which waits for it
  to go, then fails; `remove_launcher/1` removes one that never ran.

  Before that it takes its claim, a file beside it that `start/3` takes
  instead when it gives up on a start. A launcher that finds the claim
  gone exits and runs nothing, so a start that was given up can never
  give the session a second agent. The claim holds `note`: the harness's
  ID for the session (`:native_session_id`), the number of the input that
  goes with the launch (`:input_seq`) and the `:prepare_wait` that `start/4`
  is given, and never the token. Writing
  a launcher does away with the claims of those before it.

  Git's numbered settings are exported afresh when the operator has made
  one of them the server's alone (`Joseph.ServerEnv.git_env/1`), unless
  `env` has a set of its own.

  When `note` has a `:sandbox` (`Joseph.Sandbox`, as a launch context of
  a sandboxed session does), the script runs `argv` inside it and exports
  nothing. Bubblewrap is started with an empty environment and given, in
  this order: the variables the sandbox passes on, each only if the tmux
  server has it; then its options, with `env` and the sandbox's own
  variables among them, which it reads from a file the script has opened
  and removed (`sandbox.args`, written as the launcher is). So the agent
  has exactly the variables that are named, and the session's token is
  on no command line, in no process outside the sandbox and in no file
  once the agent runs.

  `argv` has the brief in it for most harnesses, so it goes to the sandbox
  in the same way, in a file the script has opened and removed
  (`sandbox.agent`). The brief is then on no command line but the agent's
  own, where a harness takes its first message in no other way.

  Bubblewrap does not run `argv` itself. It runs a shell (`/bin/sh`)
  that reads it, checks the command is there and becomes the agent. With
  `:prepare` in `note`, lines of shell, it runs those first, with `argv` as
  their arguments, and becomes the agent only when they end well. A process it
  leaves beside it writes `inside` to `sandbox.inside`, a file beside the
  launcher that the script opened for it, once the shell has become the
  agent. With a `:prepare` the shell itself writes there before and after
  it (`preparing`, `prepared`). Nothing outside the sandbox writes there
  and a failed `exec` leaves that last word out, so `start/3` and
  `last_launch/1` take a sandboxed agent to have started only once the
  file ends with it, or once bubblewrap has written to
  `sandbox.status` that the agent ended with status 0.

  First of all the shell looks at each of the sandbox's `:pins`, and ends
  when a folder mounted there is not the one the server checked. It has
  until the end of the time `start/4` would wait, by the machine's boot
  clock, as the claim says, and once that is up it runs neither what has
  to be done first nor the agent, and ends with a status of its own.

  A sandbox with a memory limit (`Joseph.Sandbox.scope/0`) is started in
  its scope, under a shell that waits for it and then leaves word of the
  processes the limit stopped, if any.

  When it raises, the two files with the token and the brief are gone.
  """
  def launcher(runtime_dir, argv, env, note \\ %{}) do
    path = Path.join(runtime_dir, @launcher)
    clock = if match?(%Joseph.Sandbox{}, note[:sandbox]), do: deadline(note)
    claim = claim!(runtime_dir, note, clock)
    # What an earlier launch left word of is not about this one, whatever
    # limit this one has.
    File.rm(Joseph.Sandbox.memory_marker(runtime_dir))

    write = fn run -> write_launcher!(path, claim, run) end

    case note[:sandbox] do
      %Joseph.Sandbox{} = sandbox ->
        try do
          Joseph.PrivateFile.write!(
            Path.join(runtime_dir, @sandbox_agent),
            agent_file(argv, note[:prepare])
          )

          write.(sandboxed(runtime_dir, sandbox, env, clock))
        catch
          kind, reason ->
            discard_sandboxed(runtime_dir)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      _none ->
        write.([exports(env), "exec ", Enum.map_join(argv, " ", &shell_quote/1), "\n"])
    end

    [System.find_executable("sh") || "/bin/sh", path]
  end

  defp write_launcher!(path, claim, run) do
    Joseph.PrivateFile.write!(path, [
      Joseph.ServerEnv.strip_script(),
      ["mv -f -- ", shell_quote(claim <> ".waiting"), " ", shell_quote(claim <> ".ran")],
      ~s( || { echo "joseph: this start was given up" >&2; exit 70; }\n),
      ~s(rm -f -- "$0" && ! [ -e "$0" ] || ),
      ~s({ echo "joseph: the launcher could not remove itself" >&2; exit 70; }\n),
      run
    ])
  end

  @name ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  defp exports(env) do
    env = if env["GIT_CONFIG_COUNT"], do: env, else: Map.merge(Joseph.ServerEnv.git_env(), env)

    for {key, value} <- Enum.sort(env), value != nil do
      unless key =~ @name, do: raise(ArgumentError, "bad name #{key}")
      ["export ", key, "=", shell_quote(to_string(value)), "\n"]
    end
  end

  # Bubblewrap reads its options from the file as they are, each ended by
  # a zero byte, so no value needs quoting and none can hold that byte.
  defp sandboxed(runtime_dir, %Joseph.Sandbox{} = sandbox, env, clock) do
    file = Path.join(runtime_dir, @sandbox_args)
    agent = Path.join(runtime_dir, @sandbox_agent)
    [file_q, agent_q] = Enum.map([file, agent], &shell_quote/1)
    env = Map.merge(sandbox.env, env)

    settings =
      for {key, value} <- Enum.sort(env), value != nil do
        unless key =~ @name, do: raise(ArgumentError, "bad name #{key}")
        ["--setenv", key, to_string(value)]
      end

    options = sandbox.args ++ List.flatten(settings)

    if Enum.any?(options, &String.contains?(&1, <<0>>)),
      do: raise(ArgumentError, "a zero byte in the sandbox's options")

    Joseph.PrivateFile.write!(file, Enum.map(options, &[&1, 0]))

    # Written anew and empty for each launch, so that what an earlier one
    # said counts for nothing.
    marker = Path.join(runtime_dir, @sandbox_inside)
    status = Path.join(runtime_dir, @sandbox_status)
    for path <- [marker, status], do: Joseph.PrivateFile.write!(path, "")

    pass =
      for name <- sandbox.pass, name =~ @name, not Map.has_key?(env, name) do
        ~s(if [ "${#{name}+x}" ]; then set -- "$@" --setenv #{name} "$#{name}"; fi\n)
      end

    open = [
      ["exec 9< ", file_q, " 6< ", agent_q],
      ~s( || { echo "joseph: the sandbox's options could not be read" >&2; exit 70; }\n),
      ["rm -f -- ", file_q, " ", agent_q],
      [" && ! [ -e ", file_q, " ] && ! [ -e ", agent_q, " ] || "],
      ~s({ echo "joseph: the sandbox's options could not be removed" >&2; exit 70; }\n),
      ["exec 8> ", shell_quote(marker), " 7> ", shell_quote(status)],
      ~s( || { echo "joseph: the sandbox's start could not be recorded" >&2; exit 70; }\n)
    ]

    command = [
      [shell_quote(sandbox.command), ~s( --clearenv "$@" --json-status-fd 7 --args 9 -- )],
      [@inside_shell, " -c ", shell_quote(@inside), " sh "],
      shell_quote(sandbox.stat || ""),
      case clock do
        {boot, _up, until} -> [" ", shell_quote(boot), " ", Integer.to_string(until)]
        nil -> " '' ''"
      end,
      for({folder, identity} <- sandbox.pins, do: [" ", shell_quote(folder), " ", identity]),
      "\n"
    ]

    case sandbox.scope do
      [] -> [open, "set --\n", pass, "exec ", command]
      scope -> ["set --\n", pass, scoped(runtime_dir, scope, open), command]
    end
  end

  # What the shell inside reads: the agent's command, as its own arguments,
  # and what to do before it, with the words that say so.
  defp agent_file(argv, prepare) do
    {began, done} = if prepare, do: {"echo preparing >&8", "echo prepared >&8"}, else: {":", ":"}

    [
      ["set -- ", Enum.map_join(argv, " ", &shell_quote/1), "\n"],
      ["began() { ", began, "; }\n", "done_first() { ", done, "; }\n"],
      ["prepare() {\n", prepare || ":", "\n}\n"]
    ]
  end

  # Under a memory limit the sandbox runs in a scope (`Joseph.Sandbox.scope/0`),
  # as the child of a small shell that is in the scope too. When the
  # sandbox has ended, that shell reads from the scope's own counters how
  # many processes a memory limit stopped (`oom_kill`), and how often the
  # scope's own limit was reached (`oom`, which stays at nothing when it
  # was the limit on all the tasks together that stopped them). It leaves
  # the two numbers in the launch folder, which the task cannot write to,
  # for the server to tell the user (`Joseph.Sandbox.memory_report/1`).
  # The sandbox's options are opened by the child alone, so the shell
  # that waits never holds them.
  defp scoped(runtime_dir, scope, open) do
    marker = Joseph.Sandbox.memory_marker(runtime_dir)

    script = [
      "(\n",
      open,
      ~s(exec "$@"\n\)\nstatus=$?\n),
      "IFS=: read -r first second group < /proc/self/cgroup\n",
      "stopped=0 own=0\n",
      "while read -r name count; do\n",
      ~s(  case "$name" in oom_kill\) stopped=$count ;; oom\) own=$count ;; esac\n),
      ~s(done < "/sys/fs/cgroup$group/memory.events"\n),
      ~s(if [ "$stopped" -gt 0 ]; then echo "$stopped $own" > ),
      [shell_quote(marker), "; fi\n"],
      ~s(exit "$status"\n)
    ]

    [
      Joseph.Sandbox.scope_setup(),
      ["exec ", Enum.map_join(scope, " ", &shell_quote/1)],
      [" sh -c ", shell_quote(IO.iodata_to_binary(script)), " sh "]
    ]
  end

  defp claim!(runtime_dir, note, clock) do
    for {_state, name} <- claims(runtime_dir), do: File.rm(Path.join(runtime_dir, name))

    id = 8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    claim = Path.join(runtime_dir, "launch-" <> id)
    kept = Map.take(note, [:native_session_id, :input_seq, :prepare_wait])

    note =
      case clock do
        {boot, up, until} -> Map.merge(kept, %{boot: [boot, up], until: until})
        nil -> kept
      end

    File.write!(claim <> ".waiting", Jason.encode!(note))
    claim
  end

  # A sandboxed launch's claim also says when it was written by the
  # machine's boot clock, which no setting of the wall clock moves, and
  # until when the launch has to come to its agent: `{boot, now, until}`.
  # The launcher keeps to that time from inside (`@inside`), and
  # `time_up?/1` counts by it after a restart of the server, whatever the
  # settings of the server that reads it.
  defp deadline(note) do
    case boot_clock() do
      {boot, up} -> {boot, up, up + allowed(prepare_wait(note))}
      nil -> nil
    end
  end

  # `{boot_id, milliseconds since the machine started}`, from /proc, or nil.
  defp boot_clock do
    with {:ok, boot} <- File.read("/proc/sys/kernel/random/boot_id"),
         {:ok, uptime} <- File.read("/proc/uptime"),
         [seconds | _] <- String.split(uptime),
         {value, ""} <- Float.parse(seconds) do
      {String.trim(boot), round(value * 1_000)}
    else
      _ -> nil
    end
  end

  @doc "Removes the launcher in `runtime_dir` if it is still there."
  def remove_launcher(runtime_dir) do
    void(runtime_dir)
    discard_launch(Path.join(runtime_dir, @launcher))
  end

  defp discard_sandboxed(runtime_dir),
    do: for(name <- [@sandbox_args, @sandbox_agent], do: discard(Path.join(runtime_dir, name)))

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  @doc """
  Takes every variable of the server's own (`Joseph.ServerEnv`) out of
  the environment the running tmux server keeps for the sessions it
  starts, and of what it keeps for each session besides. A tmux server keeps the environment of whoever started it and
  outlives the Joseph server, so one started by an earlier release, or
  before the server's variables were kept from it, still holds them.
  The launcher removes them from each agent anyway; this is so that the
  tmux server does not go on offering them. It is also the one place
  that removes a name of the server's that is not a shell identifier,
  such as `JOSEPH_A-B`, which a shell passes on to what it runs but
  cannot unset (`Joseph.ServerEnv.strip_script/0`).

  It starts no tmux server, and one that is not running has nothing to
  scrub. Each tmux command it runs has `timeout` milliseconds (5 seconds
  by default), so a tmux server that does not answer cannot hold up
  whoever asked.

  Returns `{:ok, names}` with the names it asked tmux to remove, or
  `{:error, reason}` when tmux could not be asked or did not answer in
  time.
  """
  def scrub(timeout \\ 5_000) do
    with {:ok, global} <- scrub_table(["-g"], timeout),
         {:ok, output} <- tmux(["list-sessions", "-F", "\#{session_name}"], timeout) do
      output
      |> String.split("\n", trim: true)
      |> Enum.reduce_while({:ok, global}, fn session, {:ok, names} ->
        # A session that ended in the meantime has nothing left to scrub.
        case scrub_table(["-t", "=" <> session], timeout) do
          {:ok, more} ->
            {:cont, {:ok, Enum.uniq(names ++ more)}}

          error ->
            if probe_result(error) == :gone, do: {:cont, {:ok, names}}, else: {:halt, error}
        end
      end)
    else
      error -> if probe_result(error) == :gone, do: {:ok, []}, else: error
    end
  end

  defp scrub_table(table, timeout) do
    with {:ok, output} <- tmux(["show-environment" | table], timeout),
         [_ | _] = names <- own_names(output),
         {:ok, _} <-
           names
           |> Enum.map(&(["set-environment"] ++ table ++ ["-u", &1]))
           |> Enum.intersperse([";"])
           |> List.flatten()
           |> tmux(timeout) do
      {:ok, names}
    else
      [] -> {:ok, []}
      {:error, _} = error -> error
    end
  end

  # What an agent is given by name, which a clean agent has.
  @agent_names ~w(JOSEPH_MCP_SOCKET JOSEPH_MCP_TOKEN JOSEPH_FILES_DIR JOSEPH_FILES_URL)

  @doc """
  The processes of the server's tmux that still hold variables of the
  server's own in their environment, which `scrub/1` cannot reach. Each
  keeps the environment it was started with until it exits. They are
  given as `%{pid: pid, kind: kind, session: name | nil, names: names}`,
  with only the names, never the values:

    * `:tmux`, tmux's own process;
    * `:agent`, a pane's process;
    * `:program`, anything an agent has started, whether it is still under
      the pane or has left it (`setsid`, `nohup`, a daemon), which outlives
      the agent and even tmux. One that has left is known by the `TMUX`
      variable it inherited, and its session is then not known.

  The first two hold a variable when they have its name. An agent also
  starts programs that have such names of their own, such as `joseph mcp`
  or a project's development server, so a `:program` counts only for a
  variable that has the value this server has now. For git's numbered
  settings that is a private setting's key and value together, under any
  number, and for `RELEASE_COOKIE` the cookie this server runs with or the
  one kept in its state directory, which a server from before had with
  distribution off.

  Gives `{:ok, holders, unread}`, where `unread` are the process IDs under
  tmux whose environment could not be read, or `{:error, reason}`.
  """
  def holders(timeout \\ 5_000) do
    with {:ok, server} <- server_pid(timeout),
         {:ok, panes} <- panes(server, timeout) do
      parents = parents()
      known = Map.new(panes, fn {pid, session} -> {pid, {:agent, session}} end)
      known = if server, do: Map.put(known, server, {:tmux, nil}), else: known
      server_only = Joseph.ServerEnv.server_only()
      current = current(server_only)

      {holders, unread} =
        for pid <- Enum.sort(Map.keys(parents)),
            to_string(pid) != System.pid(),
            reduce: {[], []} do
          {holders, unread} ->
            place = known[pid] || under(pid, parents, known)

            case held(pid, place, server_only, current) do
              :unread ->
                {holders, [pid | unread]}

              {_kind, _session, []} ->
                {holders, unread}

              {kind, session, names} ->
                {[%{pid: pid, kind: kind, session: session, names: names} | holders], unread}
            end
        end

      {:ok, Enum.reverse(holders), Enum.reverse(unread)}
    end
  end

  # tmux's own process, or nil when it is not running. Asked for by
  # itself, since a server may have no panes.
  defp server_pid(timeout) do
    case tmux(["display-message", "-p", "\#{pid}"], timeout) do
      {:ok, output} -> {:ok, output |> String.trim() |> String.to_integer()}
      error -> if probe_result(error) == :gone, do: {:ok, nil}, else: error
    end
  end

  defp panes(nil, _timeout), do: {:ok, []}

  defp panes(_server, timeout) do
    case tmux(["list-panes", "-a", "-F", "\#{pane_pid} \#{session_name}"], timeout) do
      {:ok, output} ->
        {:ok,
         for line <- String.split(output, "\n", trim: true) do
           [pid, session] = String.split(line, " ", parts: 2)
           {String.to_integer(pid), session}
         end}

      {:error, {:tmux, "no current target" <> _}} ->
        {:ok, []}

      error ->
        if probe_result(error) == :gone, do: {:ok, []}, else: error
    end
  end

  # Each process on the machine with its parent.
  defp parents do
    for name <- File.ls!("/proc"),
        {pid, ""} <- [Integer.parse(name)],
        {:ok, stat} <- [File.read("/proc/#{pid}/stat")],
        # The name of the program, in brackets, can hold anything.
        [_state, parent | _] <- [stat |> String.split(")") |> List.last() |> String.split()],
        into: %{},
        do: {pid, String.to_integer(parent)}
  end

  # What a process is below: a pane, tmux itself, or neither (nil).
  defp under(pid, parents, known) do
    case parents[pid] do
      parent when parent in [nil, 0, 1] ->
        nil

      parent ->
        case known[parent] do
          nil -> under(parent, Map.delete(parents, pid), known)
          {_kind, session} -> {:program, session}
        end
    end
  end

  defp held(pid, place, server_only, current) do
    case File.read("/proc/#{pid}/environ") do
      {:ok, environ} ->
        env =
          for entry <- String.split(environ, <<0>>, trim: true),
              [name, value] <- [String.split(entry, "=", parts: 2)],
              into: %{},
              do: {name, value}

        case place || if(ours?(env["TMUX"]), do: {:program, nil}) do
          nil -> {nil, nil, []}
          {:program, session} -> {:program, session, Enum.sort(same(env, current))}
          {kind, session} -> {kind, session, named(env, server_only)}
        end

      # It has ended, or is nothing to do with tmux as far as can be told.
      {:error, reason} when reason in [:enoent, :esrch] or place == nil ->
        {nil, nil, []}

      {:error, _reason} ->
        :unread
    end
  end

  # Whether `TMUX` (the socket's path, then two numbers) is this server's.
  defp ours?(nil), do: false
  defp ours?(tmux), do: tmux |> String.split(",") |> hd() |> Path.basename() == socket()

  defp named(env, server_only) do
    names =
      for {name, _value} <- env,
          name not in @agent_names,
          not Joseph.ServerEnv.git?(name),
          Joseph.ServerEnv.own?(name, server_only),
          do: name

    Enum.sort(names ++ private_git(env, server_only))
  end

  # A clean agent has numbered settings for git as well, under the same
  # names, so these are told by what they say.
  defp private_git(env, server_only) do
    if Enum.any?(server_only, &Joseph.ServerEnv.git?/1) do
      passed_on = Joseph.ServerEnv.git_settings()

      for {"GIT_CONFIG_VALUE_" <> n = name, value} <- env,
          key = env["GIT_CONFIG_KEY_" <> n],
          key != "core.hooksPath",
          {key, value} not in passed_on,
          do: name
    else
      []
    end
  end

  # A shorter value, such as `true` or a port, says nothing of where a
  # program got it.
  @telling 8

  # The server's variables as they are now, for telling whether a program
  # has them from the server: the values by name, the private settings for
  # git as `{key, value}`, and the cookies. The release's other variables
  # are left out, since the `joseph` command has the same ones, and so are
  # git's numbered variables, whose numbers change when one is private.
  defp current(server_only) do
    key = Application.get_env(:joseph, JosephWeb.Endpoint, [])[:secret_key_base]
    env = System.get_env()

    values =
      for {name, value} <- Map.put(env, "SECRET_KEY_BASE", key || ""),
          byte_size(value) >= @telling,
          name not in @agent_names,
          name not in Joseph.ServerEnv.runtime(),
          not String.starts_with?(name, "RELEASE_"),
          not Joseph.ServerEnv.git?(name),
          Joseph.ServerEnv.own?(name, server_only),
          into: %{},
          do: {name, value}

    cookies =
      for cookie <- [env["RELEASE_COOKIE"], kept_cookie()],
          is_binary(cookie),
          cookie != "none",
          byte_size(cookie) >= @telling,
          into: MapSet.new(),
          do: cookie

    %{values: values, git: private_git_settings(env, server_only), cookies: cookies}
  end

  # The settings for git that the server has and passes on to nothing.
  defp private_git_settings(env, server_only) do
    if Enum.any?(server_only, &Joseph.ServerEnv.git?/1) do
      passed_on = Joseph.ServerEnv.git_settings(env)

      for {"GIT_CONFIG_VALUE_" <> n, value} <- env,
          key = env["GIT_CONFIG_KEY_" <> n],
          key not in [nil, "core.hooksPath"],
          {key, value} not in passed_on,
          into: MapSet.new(),
          do: {key, value}
    else
      MapSet.new()
    end
  end

  # The cookie the start script keeps in the state directory. A server
  # from before ran with it whether distribution was on or not, so a
  # program left from then may have it.
  defp kept_cookie do
    with [dir | _] <- String.split(System.get_env("STATE_DIRECTORY") || "", ":", trim: true),
         {:ok, cookie} <- File.read(Path.join(dir, "release_cookie")) do
      String.trim(cookie)
    else
      _ -> nil
    end
  end

  defp same(env, current) do
    values = for {name, value} <- env, current.values[name] == value, do: name

    git =
      for {"GIT_CONFIG_VALUE_" <> n = name, value} <- env,
          MapSet.member?(current.git, {env["GIT_CONFIG_KEY_" <> n], value}),
          do: name

    cookie =
      if MapSet.member?(current.cookies, env["RELEASE_COOKIE"]), do: ["RELEASE_COOKIE"], else: []

    values ++ git ++ cookie
  end

  # `show-environment` prints `NAME=value`, and `-NAME` for a variable
  # marked as removed. A line of a value that looks like one names a
  # variable tmux does not have, and unsetting that does nothing. Names
  # are taken whatever characters they have, since a shell cannot remove
  # the ones that are not identifiers and this can.
  defp own_names(output) do
    server_only = Joseph.ServerEnv.server_only()

    for line <- String.split(output, "\n", trim: true),
        not String.starts_with?(line, "-"),
        [name, _value] <- [String.split(line, "=", parts: 2)],
        name != "",
        Joseph.ServerEnv.own?(name, server_only),
        uniq: true,
        do: name
  end

  @doc "Whether the session's tmux session is there for certain (see `presence/1`)."
  def alive?(%Session{} = session), do: presence(session) == :alive

  @doc """
  Whether the session's tmux session is there: `:alive`, `:gone` when
  tmux says it has no such session or its server is not running, or
  `{:error, reason}` when tmux could not be asked (the command failed in
  another way, or could not be run). A check that failed says nothing
  about the agent.
  """
  def presence(%Session{} = session) do
    probe_result(tmux(["has-session", "-t", target(session)]))
  end

  @doc """
  The session's agent as a harness's `status/1` gives it: `:running`,
  `:exited`, or `:unknown` when tmux could not be asked. A session whose
  last start was given up has no agent, whatever tmux still has under its
  name: that is a shell about to end, and nothing may be typed into it.
  """
  def status(%Session{id: id} = session) do
    case presence(session) do
      :alive -> if given_up?(id), do: :exited, else: :running
      :gone -> :exited
      {:error, _reason} -> :unknown
    end
  end

  defp given_up?(id) do
    Joseph.Paths.get(:runtime)
    |> Path.join(id)
    |> claims()
    |> Enum.any?(&match?({"void", _name}, &1))
  end

  # What tmux says when the session is not there: it has no such session,
  # or no server answers at the socket (no socket file, or one left by a
  # server that has gone).
  @gone ~r/can't find session|session not found|no server running|error connecting to .*\((No such file or directory|Connection refused)\)/

  @doc false
  # What tmux's answer to `has-session` says about the session.
  def probe_result({:ok, _output}), do: :alive

  def probe_result({:error, {:tmux, output}}) when is_binary(output) do
    if output =~ @gone, do: :gone, else: {:error, {:tmux, output}}
  end

  def probe_result({:error, reason}), do: {:error, reason}

  @doc """
  When the tmux server started, to the second, or `:none` when none runs.
  `{:error, reason}` when tmux could not be asked.
  """
  def server_since do
    with {:ok, output} <- tmux(["display-message", "-p", "\#{start_time}"]),
         {seconds, ""} <- output |> String.trim() |> Integer.parse() do
      DateTime.from_unix(seconds)
    else
      {:error, _reason} = error -> if probe_result(error) == :gone, do: :none, else: error
      _ -> {:error, :unreadable}
    end
  end

  @doc """
  Types `text` into the session and presses Enter. The text goes in as one
  paste, so line breaks in it do not submit it early.

  `{:error, reason}` means that the agent does not have the text, which may
  be given again. `:unsure` means that tmux did not answer when the text
  was pasted or when Enter was pressed. The text may then be in the agent's
  input box, may get there when tmux catches up, or may have been sent. The
  screen cannot say which: a box is empty after a message was sent, and
  also before a slow agent has drawn it. So nothing more is typed, and the
  text must not be sent again unless a person chooses that.

  Options:

    * `:state` is the adapter's reader of the screen, which gives `:prompt`,
      `:draft` or `:dialog` for a capture with its colours. With it nothing
      is typed unless the screen shows an empty prompt, and the answer is
      otherwise `{:hold, state}`. Without it the screen is not read.
    * `:typing` is a function called just before the text is pasted.
  """
  def submit(%Session{} = session, text, runtime_dir, opts \\ []) do
    with :prompt <- shown(session, opts[:state]),
         :ok <- paste(session, text, runtime_dir, opts[:typing] || fn -> :ok end) do
      Process.sleep(@paste_settle_ms)

      case send_key(session, "Enter") do
        :ok -> :ok
        {:error, :timeout} -> :unsure
        # The text is in the box, unless the agent has gone with it.
        error -> if presence(session) == :gone, do: error, else: :unsure
      end
    else
      shown when shown in [:draft, :dialog] -> {:hold, shown}
      not_typed -> not_typed
    end
  end

  defp shown(_session, nil), do: :prompt

  defp shown(session, state) do
    with {:ok, screen} <- capture(session, escapes: true), do: state.(screen)
  end

  # tmux deletes the buffer as it pastes it (`-d`), and only then. The
  # agents of every task share the tmux server, so a text that was not
  # pasted is taken out of it here. The buffer's name is this paste's
  # own, also across restarts of the server, so that taking it out late
  # cannot touch the next message.
  defp paste(session, text, runtime_dir, typing) do
    buffer = "#{name(session)}-#{Ecto.UUID.generate()}"
    file = Path.join(runtime_dir, "input")
    File.write!(file, text)

    try do
      with {:ok, _} <- tmux(["load-buffer", "-b", buffer, file]) do
        typing.()

        case tmux(["paste-buffer", "-p", "-d", "-b", buffer, "-t", pane(session)]) do
          {:ok, _} -> :ok
          {:error, :timeout} -> :unsure
          error -> error
        end
      end
    catch
      kind, reason ->
        delete_buffer(buffer)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      :ok ->
        :ok

      not_pasted ->
        delete_buffer(buffer)
        not_pasted
    end
  after
    File.rm(Path.join(runtime_dir, "input"))
  end

  # In a process of its own: a tmux that did not answer may not answer
  # this either, and the caller has waited long enough. tmux takes its
  # commands in turn, so a paste it is still to do comes first. One that
  # fails is tried once more after a pause. A buffer that has gone gives an
  # error too, and the second try does no harm.
  defp delete_buffer(buffer) do
    timeout = Keyword.get(config(), :delete_buffer_timeout, @delete_buffer_timeout_ms)
    delete = fn -> tmux(["delete-buffer", "-b", buffer], timeout) end

    Task.start(fn ->
      with {:error, _reason} <- delete.() do
        Process.sleep(Keyword.get(config(), :delete_buffer_retry, @delete_buffer_retry_ms))
        delete.()
      end
    end)
  end

  def send_key(%Session{} = session, key) do
    with {:ok, _} <- tmux(["send-keys", "-t", pane(session), key]), do: :ok
  end

  @doc """
  Ends the session's agent: kills its tmux session, and when the pane's
  process outlives the hangup that sends it, or leaves processes of its
  group behind, sends `KILL` to the group. Returns `:ok` only when tmux
  has no such session and nothing of the pane's process group is left,
  which is also what a session that had gone already gives; otherwise
  `{:error, reason}`: `:still_running` while tmux still has the session,
  `{:still_running, pid}` for a process group that `KILL` did not end, or
  tmux's error when it could not be asked.
  """
  def kill(%Session{} = session) do
    pid = pane_pid(session)

    # A tmux that did not say which process it was leaves nothing to look
    # for, so the agent cannot be said to have gone.
    with :ok <- kill_session(session, 2),
         {:ok, pid} <- pid,
         do: reap(pid)
  end

  defp kill_session(session, tries) do
    tmux(["kill-session", "-t", target(session)])

    case presence(session) do
      :gone -> :ok
      :alive when tries > 1 -> kill_session(session, tries - 1)
      :alive -> {:error, :still_running}
      {:error, reason} -> {:error, reason}
    end
  end

  # The process tmux started in the pane. tmux makes it the leader of a
  # session and process group of its own, which the agent's children
  # share.
  defp pane_pid(session) do
    with {:ok, output} <-
           tmux(["display-message", "-p", "-t", pane(session), "\#{pane_pid}"]),
         {pid, ""} when pid > 1 <- Integer.parse(String.trim(output)) do
      {:ok, pid}
    else
      {:error, :timeout} -> {:error, :timeout}
      _ -> {:ok, nil}
    end
  end

  @reap_wait_ms 1_000
  @reap_poll_ms 20

  defp reap(nil), do: :ok

  defp reap(pid) do
    if gone_within?(pid, @reap_wait_ms) do
      :ok
    else
      signal_group(pid, "KILL")
      if gone_within?(pid, @reap_wait_ms), do: :ok, else: {:error, {:still_running, pid}}
    end
  end

  defp gone_within?(pid, wait) do
    cond do
      not group_alive?(pid) ->
        true

      wait <= 0 ->
        false

      true ->
        Process.sleep(@reap_poll_ms)
        gone_within?(pid, wait - @reap_poll_ms)
    end
  end

  # The shell's own `kill`, since no `kill` program need be on the path.
  # The process itself is asked too, in case it left its group. The signal
  # goes after `-s`, since dash refuses a `--` that follows `-TERM`.
  defp group_alive?(pid) do
    match?({_, 0}, shell(~s(kill -s 0 -- "-$1" 2>/dev/null || kill -s 0 "$1" 2>/dev/null), pid))
  end

  defp signal_group(pid, signal) do
    shell(~s(kill -s #{signal} -- "-$1" 2>/dev/null; kill -s #{signal} "$1" 2>/dev/null), pid)
  end

  defp shell(script, pid) do
    System.cmd(System.find_executable("sh") || "/bin/sh", ["-c", script, "sh", to_string(pid)],
      stderr_to_stdout: true,
      env: Joseph.ServerEnv.child()
    )
  end

  @doc """
  Ends the session's agent, as `kill/1` does, and removes the files in
  its runtime folder that hold its token, `names` besides the launcher:
  they are written again when it is resumed. The files go whatever the
  kill gave, and its result is returned.
  """
  def stop(%Session{id: id} = session, names \\ []) do
    result = kill(session)

    try do
      runtime = Path.join(Joseph.Paths.get(:runtime), id)
      void(runtime)
      Enum.each([@launcher | names], &discard(Path.join(runtime, &1)))
    rescue
      _ -> :ok
    end

    result
  end

  @doc """
  The visible screen as text. With `escapes: true` the text keeps its
  colours and attributes as control sequences. With `join: true` a line
  the pane wrapped comes out whole, so that a token longer than the pane
  is wide is one word for the masking; that is the text an agent reads.
  A screen read for its state keeps the rows as they show.
  """
  def capture(%Session{} = session, opts \\ []) do
    escapes = if Keyword.get(opts, :escapes, false), do: ["-e"], else: []
    join = if Keyword.get(opts, :join, false), do: ["-J"], else: []
    tmux(["capture-pane", "-p"] ++ escapes ++ join ++ ["-t", pane(session)])
  end

  @doc """
  What `read`, an adapter's reader of dialogs, makes of the session's
  screen, or `nil`. The rows as they show say whether a dialog is there;
  its message is read again with the lines the pane wrapped whole, so that
  a token over two rows is one word for the masking.
  """
  def waiting(%Session{} = session, read) when is_function(read, 1) do
    with {:ok, screen} <- capture(session, escapes: true),
         %{kind: kind} = waiting <- read.(screen) do
      with {:ok, joined} <- capture(session, escapes: true, join: true),
           %{kind: ^kind, message: message} when is_binary(message) <- read.(joined) do
        %{waiting | message: message}
      else
        _ -> waiting
      end
    else
      _ -> nil
    end
  end

  @doc "Whether the program in the session's pane has asked for pastes to be bracketed."
  def bracketed_paste?(%Session{} = session) do
    match?(
      {:ok, "1" <> _},
      tmux(["display-message", "-p", "-t", pane(session), "\#{bracket_paste_flag}"])
    )
  end

  @doc "The text of the paste buffer `name`, exactly as it was copied."
  def buffer(name) when is_binary(name) do
    tmux(["show-buffer", "-b", name])
  end

  @doc """
  When the session's window last showed anything new, as tmux has it, or
  `nil` if tmux cannot say.
  """
  def last_output(%Session{} = session) do
    with {:ok, output} <-
           tmux(["display-message", "-p", "-t", pane(session), "\#{window_activity}"]),
         {seconds, _rest} <- Integer.parse(String.trim(output)),
         {:ok, at} <- DateTime.from_unix(seconds) do
      at
    else
      _ -> nil
    end
  end

  @doc "The path of the tmux binary."
  def executable do
    command = Keyword.get(config(), :command, "tmux")
    System.find_executable(command) || command
  end

  @doc "The arguments that attach a control-mode client to the session."
  def control_args(%Session{} = session) do
    ["-L", Keyword.get(config(), :socket, "joseph"), "-C", "attach", "-t", target(session)]
  end

  @doc """
  The tmux command that turns off the server's message log. tmux logs
  every command it runs, arguments and all, and shows the log to anyone
  who can reach its server. What the user types in a task's terminal goes
  to tmux as such commands. With a limit of 0 it keeps none, and drops
  those it has with the next command.
  """
  def no_message_log, do: ["set-option", "-s", "message-limit", "0"]

  # Turns the log off once a session has started. That is a command of its
  # own, since tmux drops the rest of a line when a command in it fails,
  # and it comes after `new-session`, which may be what starts the tmux
  # server: before that there is none to set it on.
  defp without_message_log(:ok) do
    with {:error, _} = error <- tmux(no_message_log()),
         # An agent that ended at once can take the tmux server with it.
         true <- probe_result(error) != :gone do
      Logger.warning(
        "tmux did not turn off its message log, so agents may be able to read what is typed in a task's terminal"
      )
    end

    :ok
  end

  defp without_message_log(error), do: error

  @doc "The name of the server's tmux socket, as `tmux -L` takes it."
  def socket, do: Keyword.get(config(), :socket, "joseph")

  defp config, do: Application.get_env(:joseph, __MODULE__, [])

  # The `=` makes tmux match the name exactly instead of by prefix.
  defp target(session), do: "=" <> name(session)

  # The trailing colon makes it a pane target: the session's active pane.
  defp pane(session), do: target(session) <> ":"

  # The time limit ends the client, not only the wait (`Joseph.Command`).
  # That also keeps the server's own variables from it: a tmux client that
  # finds no server starts one, which keeps the client's environment for
  # every session after.
  defp tmux(args, timeout \\ nil) do
    command = Keyword.get(config(), :command, "tmux")
    timeout = timeout || Keyword.get(config(), :timeout, @timeout_ms)

    case Joseph.Command.run(command, ["-L", socket() | args],
           timeout: timeout,
           kill_after: @kill_after_ms,
           stderr_to_stdout: true
         ) do
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, {:tmux, String.trim(output)}}
      :timeout -> {:error, :timeout}
    end
  rescue
    error in ErlangError -> {:error, {:tmux, error.original}}
  end
end
