defmodule Joseph.Harness.Tmux do
  @moduledoc """
  Runs agents in tmux sessions on a tmux server of Joseph's own, separate
  from any tmux the user runs. Each Joseph session has one tmux session,
  which ends when the agent's process exits.

  Configuration, under `config :joseph, Joseph.Harness.Tmux`: `:command`
  (the tmux binary) and `:socket` (the tmux server's socket name).
  """

  require Logger

  alias Joseph.Sessions.Session

  # Long enough for an agent's terminal UI to finish taking in a paste
  # before the Enter that submits it.
  @paste_settle_ms 300

  @launcher "launch.sh"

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
  """
  def start(%Session{} = session, argv, cwd) do
    args =
      ["new-session", "-d", "-s", name(session), "-x", "200", "-y", "50", "-c", cwd] ++ argv

    case tmux(args) do
      {:ok, _} ->
        with [_sh, path] <- argv, @launcher <- Path.basename(path) do
          launched(session, path)
        else
          _ -> :ok
        end

      error ->
        # A launcher that never ran still holds the environment.
        with [_sh, path] <- argv, @launcher <- Path.basename(path), do: discard(path)
        error
    end
    |> without_message_log()
  end

  # How long a launcher has to remove itself once tmux has started it.
  @launch_wait_ms 10_000
  @launch_poll_ms 10
  @no_file [{:error, :enoent}, {:error, :enotdir}]

  # The launcher removes itself as it starts. One still there after
  # `@launch_wait_ms` never ran, or could not remove itself and ran
  # nothing (`launcher/3`), and it holds the session's token: the
  # session is ended and the file removed, and the start has failed. A
  # file that cannot be looked for is not taken to be gone.
  defp launched(session, path) do
    if within?(fn -> File.lstat(path) in @no_file end, @launch_wait_ms, @launch_poll_ms) do
      :ok
    else
      kill_session(session, 2)
      discard(path)

      Logger.error(
        "The launcher of #{name(session)} did not remove itself, so the agent was not started"
      )

      {:error, :launcher_left}
    end
  end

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

  Git's numbered settings are exported afresh when the operator has made
  one of them the server's alone (`Joseph.ServerEnv.git_env/1`), unless
  `env` has a set of its own.
  """
  def launcher(runtime_dir, argv, env) do
    path = Path.join(runtime_dir, @launcher)
    env = if env["GIT_CONFIG_COUNT"], do: env, else: Map.merge(Joseph.ServerEnv.git_env(), env)

    exports =
      for {key, value} <- Enum.sort(env), value != nil do
        unless key =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, do: raise(ArgumentError, "bad name #{key}")
        ["export ", key, "=", shell_quote(to_string(value)), "\n"]
      end

    Joseph.PrivateFile.write!(path, [
      Joseph.ServerEnv.strip_script(),
      ~s(rm -f -- "$0" && ! [ -e "$0" ] || ),
      ~s({ echo "joseph: the launcher could not remove itself" >&2; exit 70; }\n),
      exports,
      "exec ",
      Enum.map_join(argv, " ", &shell_quote/1),
      "\n"
    ])

    [System.find_executable("sh") || "/bin/sh", path]
  end

  @doc "Removes the launcher in `runtime_dir` if it is still there."
  def remove_launcher(runtime_dir) do
    discard(Path.join(runtime_dir, @launcher))
  end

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
         {:ok, output} <- tmux_within(["list-sessions", "-F", "\#{session_name}"], timeout) do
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
    with {:ok, output} <- tmux_within(["show-environment" | table], timeout),
         [_ | _] = names <- own_names(output),
         {:ok, _} <-
           names
           |> Enum.map(&(["set-environment"] ++ table ++ ["-u", &1]))
           |> Enum.intersperse([";"])
           |> List.flatten()
           |> tmux_within(timeout) do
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
    case tmux_within(["display-message", "-p", "\#{pid}"], timeout) do
      {:ok, output} -> {:ok, output |> String.trim() |> String.to_integer()}
      error -> if probe_result(error) == :gone, do: {:ok, nil}, else: error
    end
  end

  defp panes(nil, _timeout), do: {:ok, []}

  defp panes(_server, timeout) do
    case tmux_within(["list-panes", "-a", "-F", "\#{pane_pid} \#{session_name}"], timeout) do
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
  `:exited`, or `:unknown` when tmux could not be asked.
  """
  def status(%Session{} = session) do
    case presence(session) do
      :alive -> :running
      :gone -> :exited
      {:error, _reason} -> :unknown
    end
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
  Types `text` into the session and presses Enter. The text goes in as one
  paste, so line breaks in it do not submit it early.
  """
  def submit(%Session{} = session, text, runtime_dir) do
    buffer = name(session)
    file = Path.join(runtime_dir, "input")
    File.write!(file, text)

    with {:ok, _} <- tmux(["load-buffer", "-b", buffer, file]),
         {:ok, _} <- tmux(["paste-buffer", "-p", "-d", "-b", buffer, "-t", pane(session)]),
         :ok <- Process.sleep(@paste_settle_ms),
         {:ok, _} <- tmux(["send-keys", "-t", pane(session), "Enter"]) do
      :ok
    end
  after
    File.rm(Path.join(runtime_dir, "input"))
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

    with :ok <- kill_session(session, 2), do: reap(pid)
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
      pid
    else
      _ -> nil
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
  # The process itself is asked too, in case it left its group.
  defp group_alive?(pid) do
    match?({_, 0}, shell(~s(kill -0 -- "-$1" 2>/dev/null || kill -0 "$1" 2>/dev/null), pid))
  end

  defp signal_group(pid, signal) do
    shell(~s(kill -#{signal} -- "-$1" 2>/dev/null; kill -#{signal} "$1" 2>/dev/null), pid)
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

  # A tmux command with a time limit that ends the client, not only the
  # wait (`Joseph.Command`), which also keeps the server's variables from
  # it.
  defp tmux_within(args, timeout) do
    command = Keyword.get(config(), :command, "tmux")
    socket = Keyword.get(config(), :socket, "joseph")

    case Joseph.Command.run(command, ["-L", socket | args],
           timeout: timeout,
           stderr_to_stdout: true
         ) do
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, {:tmux, String.trim(output)}}
      :timeout -> {:error, :timeout}
    end
  rescue
    error in ErlangError -> {:error, {:tmux, error.original}}
  end

  defp tmux(args) do
    command = Keyword.get(config(), :command, "tmux")
    socket = Keyword.get(config(), :socket, "joseph")

    # Without the server's own variables: a tmux client that finds no
    # server starts one, which keeps the client's environment for every
    # session after.
    case System.cmd(command, ["-L", socket | args],
           stderr_to_stdout: true,
           env: Joseph.ServerEnv.child()
         ) do
      {output, 0} -> {:ok, output}
      {output, _status} -> {:error, {:tmux, String.trim(output)}}
    end
  rescue
    error in ErlangError -> {:error, {:tmux, error.original}}
  end
end
