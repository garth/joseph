defmodule Joseph.ServerEnv do
  @moduledoc """
  The environment variables that are the server's own, and keeping them
  out of what the server starts.

  The server is given secrets and settings in its environment: the key
  that signs session cookies and agents' tokens (`SECRET_KEY_BASE`), the
  release's cookie (`RELEASE_COOKIE`), where the database is, which port
  to listen on. A program the server starts inherits all of it unless
  something takes it out, and an agent's shell is such a program. An
  agent has no use for any of it, and a variable it does not have cannot
  end up in a log, a bug report or a tool's telemetry, or steer a
  project's own `mix phx.server` at the live database and port.

  ## What is taken out

  The rule is a deny-list of whole namespaces with an allow-list inside
  them. A variable is the server's own (`own?/1`) when its name begins
  `JOSEPH_`, `PHX_` or `RELEASE_`, or is one of a fixed list: the
  secrets, the settings with plain names (`DATABASE_PATH`, `PORT` and so
  on), what the release's start script exports for the Erlang runtime,
  and what systemd gives the unit. Every one of those is removed, and an
  agent gets back only the few its launcher exports by name
  (`Joseph.Harness.context/2`: `JOSEPH_MCP_SOCKET`, `JOSEPH_MCP_TOKEN`
  and, for a worker, `JOSEPH_FILES_DIR` and `JOSEPH_FILES_URL`). So a
  setting added to the server later is kept from agents without anyone
  remembering to list it, as long as it follows the naming every setting
  has so far, which `test/joseph/server_env_test.exs` checks against
  the code.

  Everything else passes: `PATH`, `HOME`, the locale, and whatever the
  operator put in the service's environment for tasks (`DOCKER_HOST`, a
  toolchain's variables, a harness's own such as `CODEX_HOME` or an API
  key). A plain allow-list of everything was the other choice and was
  not taken: workers are meant to run with their user's tools and
  logins, the server cannot know the names those need on a given
  machine, and a variable missing from such a list breaks a task in a
  way that is hard to trace. The names here are the ones the server
  knows, because it reads them.

  A variable that something in the server reads under another name,
  such as a library's credential, and that no task is to have, is the
  operator's to name: `JOSEPH_SERVER_ONLY_ENV` lists such names
  (`server_only/0`), and each is then the server's own like the rest.
  The NixOS module sets it from `services.joseph.serverOnlyEnvironment`.

  ## Where

    * `forget_secrets/0`, at boot, deletes the secrets from the server's
      own process environment once the configuration has read them, so
      nothing the server starts from then on inherits them.
    * `Joseph.Harness.Tmux.launcher/3` removes every variable of the
      server's own in the agent's shell before it exports the agent's.
      This is the one that counts for an agent: its environment comes
      from tmux's server, which keeps the environment it was started
      with and outlives the Joseph server, so a tmux started by an older
      release still holds the lot.
    * `Joseph.Harness.Tmux` runs tmux itself without them (`child/1`),
      and so does the terminal's control-mode client (`port/1`), so a
      tmux server started from now on never holds them, and
      `Joseph.Harness.Tmux.scrub/0`, in a task at boot, takes them out of
      the environment a running one keeps.
    * `Joseph.Command.run/3` runs git, gh and the rest without them, so
      a repository's git hooks do not get them either, and so are the
      harnesses' own servers that the server asks for models and plan
      usage (`Joseph.Usage.Codex.AppServer`,
      `Joseph.Harness.Copilot.Headless`).

  ## What this is not

  A boundary. Agents run as the server's user: they can read the
  server's environment under `/proc`, the database file and the state
  folder where the module keeps the key. This removes the accidental
  exposure and nothing else; running tasks as another user is what would
  separate them (issue #198).
  """

  # Held nowhere but the server: with either, a process can pass for the
  # server (sign a session cookie or an agent's token, or join the node).
  @secrets ~w(SECRET_KEY_BASE RELEASE_COOKIE)

  # Every setting the server reads begins with one of these, and so does
  # everything the release's start script exports about the release.
  @prefixes ~w(JOSEPH_ PHX_ RELEASE_)

  # The server's settings with plain names (`config/runtime.exs`).
  @settings ~w(DATABASE_PATH PORT POOL_SIZE DNS_CLUSTER_QUERY)

  # What the release's start script exports for the Erlang runtime. Any
  # other Erlang sets its own.
  @runtime ~w(BINDIR ROOTDIR EMU PROGNAME)

  # What systemd gives the service's unit (systemd.exec(5), "Environment
  # Variables in Spawned Processes"): they name the server's run, its
  # sockets, its credentials, its folders and the files it is to report
  # pressure to, not the agent's. The MONITOR_ and TRIGGER_ ones are
  # given only to a unit started by another's OnSuccess=, OnFailure= or
  # trigger, and the exit ones only to ExecStop= and ExecStopPost=, but
  # a later module may start the server so.
  @unit ~w(
    INVOCATION_ID JOURNAL_STREAM SYSTEMD_EXEC_PID NOTIFY_SOCKET
    LISTEN_PID LISTEN_FDS LISTEN_FDNAMES WATCHDOG_PID WATCHDOG_USEC
    CREDENTIALS_DIRECTORY RUNTIME_DIRECTORY STATE_DIRECTORY
    CACHE_DIRECTORY LOGS_DIRECTORY CONFIGURATION_DIRECTORY
    MEMORY_PRESSURE_WATCH MEMORY_PRESSURE_WRITE IO_PRESSURE_WATCH IO_PRESSURE_WRITE
    FDSTORE PIDFILE MAINPID MANAGERPID
    SERVICE_RESULT EXIT_CODE EXIT_STATUS
    MONITOR_SERVICE_RESULT MONITOR_EXIT_CODE MONITOR_EXIT_STATUS
    MONITOR_INVOCATION_ID MONITOR_UNIT
    TRIGGER_UNIT TRIGGER_PATH TRIGGER_TIMER_REALTIME_USEC TRIGGER_TIMER_MONOTONIC_USEC
  )

  @names @secrets ++ @settings ++ @runtime ++ @unit

  # Where the operator lists further names of the server's own.
  @server_only "JOSEPH_SERVER_ONLY_ENV"

  @doc "The variables that hold a secret of the server's."
  def secrets, do: @secrets

  @doc "The server's settings with plain names, which begin with none of `prefixes/0`."
  def settings, do: @settings

  @doc "The beginnings of the names that are the server's own."
  def prefixes, do: @prefixes

  @doc "The names that are the server's own whatever they begin with, the secrets included."
  def names, do: @names

  @doc """
  The further names the operator has said are the server's alone, in
  `JOSEPH_SERVER_ONLY_ENV`, a list separated by commas or spaces
  (`services.joseph.serverOnlyEnvironment` in the NixOS module fills it).
  They are for a credential or setting that something in the server
  reads under a name of its own, such as a library's, and that no task
  is to have.
  """
  def server_only do
    case System.get_env(@server_only) do
      nil -> []
      list -> String.split(list, [",", " ", "\t", "\n"], trim: true)
    end
  end

  @doc "Whether the variable `name` is the server's own, and so kept from what it starts."
  def own?(name) when is_binary(name), do: own?(name, server_only())

  @doc "`own?/1` with the operator's names (`server_only/0`) given, for a check of many names."
  def own?(name, server_only) when is_binary(name) do
    name in @names or String.starts_with?(name, @prefixes) or name in server_only
  end

  @doc """
  Deletes the secrets from the server's process environment. The
  configuration has read them by the time the application starts, and
  nothing reads them again.
  """
  def forget_secrets do
    Enum.each(@secrets, &System.delete_env/1)
  end

  @doc """
  The `:env` option for a program the server starts: every variable of
  the server's own that is set now, removed, and then `env`, which the
  caller wants set. A name in `env` is the caller's to decide, so it is
  left as given.
  """
  def child(env \\ []) do
    given = MapSet.new(env, fn {name, _value} -> to_string(name) end)
    server_only = server_only()

    removed =
      for {name, _value} <- System.get_env(),
          own?(name, server_only),
          name not in given,
          do: {name, nil}

    removed ++ Enum.to_list(env)
  end

  @doc "`child/1` in the form `Port.open/2` takes: charlists, with `false` for a variable removed."
  def port(env \\ []) do
    for {name, value} <- child(env) do
      {to_charlist(name), if(value == nil, do: false, else: to_charlist(value))}
    end
  end

  @doc """
  Shell that removes every variable of the server's own from the
  environment of the shell that runs it, for the top of an agent's
  launcher. It uses the shell's builtins alone, so it needs nothing on
  the `PATH`.

  The fixed names are unset outright. Those known by their beginning
  have to be found, from `export -p`, which prints one variable to a
  line as `export NAME='value'` (`declare -x NAME="value"` in a bash
  that is not in POSIX mode). A line of a value that happens to look
  like that names a variable that is not set, and unsetting it does
  nothing. The patterns of the `case` have their opening bracket, since
  some shells miscount a lone closing one inside `$(...)`.

  A name that is not a shell identifier, such as `JOSEPH_A-B`, is out of
  its reach: bash, dash and busybox ash pass such a variable on to what
  they run, but `export -p` does not list it, and `unset` refuses it
  (dash, ash) or leaves it in place (bash). The server sets no such name.
  If its unit were given one, the server would still keep it from tmux
  and every other program it starts (`child/1`), and
  `Joseph.Harness.Tmux.scrub/0` takes it out of a tmux server that
  already holds it. For those names this script is one of three layers,
  and the other two do the work.
  """
  def strip_script do
    patterns = Enum.map_join(@prefixes, "|", &(&1 <> "*"))

    [
      "joseph_own=$(export -p | while IFS= read -r joseph_line; do\n",
      "  joseph_line=${joseph_line#export }\n",
      "  joseph_line=${joseph_line#declare -x }\n",
      "  joseph_line=${joseph_line%%=*}\n",
      "  case $joseph_line in\n",
      "    (*[!A-Za-z0-9_]*) ;;\n",
      "    (#{patterns}) printf '%s\\n' \"$joseph_line\" ;;\n",
      "  esac\n",
      "done)\n",
      "for joseph_line in $joseph_own; do unset \"$joseph_line\"; done\n",
      "unset joseph_own joseph_line\n",
      "unset ",
      Enum.join(@names ++ Enum.filter(server_only(), &identifier?/1), " "),
      "\n"
    ]
  end

  defp identifier?(name), do: name =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
end
