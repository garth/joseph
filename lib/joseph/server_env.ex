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
  So a credential under a name that is not listed does reach agents,
  which is the price of the choice above.

  Git takes settings from numbered variables (`GIT_CONFIG_COUNT`,
  `GIT_CONFIG_KEY_<n>`, `GIT_CONFIG_VALUE_<n>`) and exits with an error
  when one is missing. When the operator lists any of them, they are
  treated as a set: the settings with no private variable are numbered
  afresh and passed on (`git_settings/1`), and nothing else of the set is.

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
    * Every other program the server runs is started with `child/1` or
      `port/1` too, which `test/joseph/server_env_test.exs` checks in the
      code: git and gh through `Joseph.Command.run/3`, so that a
      repository's git hooks do not get them either, the harnesses' own
      servers that the server asks for models and plan usage, and the
      small ones such as `kill` and `cp`.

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
    INVOCATION_ID JOURNAL_STREAM LOG_NAMESPACE SYSTEMD_EXEC_PID NOTIFY_SOCKET
    LISTEN_PID LISTEN_PIDFDID LISTEN_FDS LISTEN_FDNAMES WATCHDOG_PID WATCHDOG_USEC
    CREDENTIALS_DIRECTORY RUNTIME_DIRECTORY STATE_DIRECTORY
    CACHE_DIRECTORY LOGS_DIRECTORY CONFIGURATION_DIRECTORY
    MEMORY_PRESSURE_WATCH MEMORY_PRESSURE_WRITE IO_PRESSURE_WATCH IO_PRESSURE_WRITE
    CPU_PRESSURE_WATCH CPU_PRESSURE_WRITE
    FDSTORE PIDFILE MAINPID MAINPIDFDID MANAGERPID MANAGERPIDFDID
    DEBUG_INVOCATION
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

  @doc "The names the release's start script exports for the Erlang runtime."
  def runtime, do: @runtime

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

  @doc """
  Whether the variable `name` is the server's own, and so kept from what
  it starts. When the operator has listed one of git's numbered settings,
  every one of them is, since they are only of use as a set:
  `git_env/1` gives the ones to pass on in their place.
  """
  def own?(name) when is_binary(name), do: own?(name, server_only())

  @doc "`own?/1` with the operator's names (`server_only/0`) given, for a check of many names."
  def own?(name, server_only) when is_binary(name) do
    name in @names or String.starts_with?(name, @prefixes) or name in server_only or
      (git?(name) and git_private?(server_only))
  end

  @git ~r/\AGIT_CONFIG_(?:COUNT|(?:KEY|VALUE)_[0-9]+)\z/

  @doc "Whether `name` is one of the variables git takes its numbered settings from."
  def git?(name), do: String.starts_with?(name, "GIT_CONFIG_") and name =~ @git

  defp git_private?(server_only), do: Enum.any?(server_only, &git?/1)

  @doc """
  The settings that `env` gives git in numbered variables and that what
  the server starts may have, as `{key, value}` in their order: those up
  to the first one missing, since git refuses a set with a gap, without
  any whose key or value variable the operator has listed
  (`server_only/0`), such as an `http.extraHeader` with the server's
  credential. With `GIT_CONFIG_COUNT` itself listed there are none.
  """
  def git_settings(env \\ System.get_env()) do
    server_only = server_only()

    count =
      with false <- "GIT_CONFIG_COUNT" in server_only,
           {n, ""} when n > 0 <- Integer.parse(env["GIT_CONFIG_COUNT"] || "") do
        n
      else
        _ -> 0
      end

    0
    |> Stream.iterate(&(&1 + 1))
    |> Stream.take(count)
    |> Stream.map(&{"GIT_CONFIG_KEY_#{&1}", "GIT_CONFIG_VALUE_#{&1}"})
    |> Stream.take_while(fn {key, value} -> is_binary(env[key]) and is_binary(env[value]) end)
    |> Stream.reject(fn {key, value} -> key in server_only or value in server_only end)
    |> Enum.map(fn {key, value} -> {env[key], env[value]} end)
  end

  @doc "The variables that give git `settings`, as a map. None at all for no settings."
  def git_variables([]), do: %{}

  def git_variables(settings) do
    settings
    |> Enum.with_index()
    |> Enum.flat_map(fn {{key, value}, n} ->
      [{"GIT_CONFIG_KEY_#{n}", key}, {"GIT_CONFIG_VALUE_#{n}", value}]
    end)
    |> Map.new()
    |> Map.put("GIT_CONFIG_COUNT", Integer.to_string(length(settings)))
  end

  @doc """
  Git's numbered variables to set where those of the server's own have
  been taken out: `git_settings/1` numbered afresh when the operator has
  listed one of them, and otherwise nothing, as they were left alone.
  """
  def git_env(env \\ System.get_env()) do
    if git_private?(server_only()), do: env |> git_settings() |> git_variables(), else: %{}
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
  left as given, and git settings the caller numbers itself are the only
  ones.
  """
  def child(env \\ []) do
    env = with_git(env)
    given = MapSet.new(env, fn {name, _value} -> to_string(name) end)
    server_only = server_only()

    removed =
      for {name, _value} <- System.get_env(),
          own?(name, server_only),
          name not in given,
          do: {name, nil}

    removed ++ env
  end

  defp with_git(env) do
    env = Enum.to_list(env)

    if Enum.any?(env, fn {name, _value} -> to_string(name) == "GIT_CONFIG_COUNT" end),
      do: env,
      else: Enum.to_list(git_env()) ++ env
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
  the `PATH`. When git's numbered settings are among them the whole set
  goes, and the launcher exports the ones that remain (`git_env/1`).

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
    server_only = server_only()

    git =
      if git_private?(server_only),
        do: ["GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_*", "GIT_CONFIG_VALUE_*"],
        else: []

    patterns = Enum.join(Enum.map(@prefixes, &(&1 <> "*")) ++ git, "|")

    # The patterns for git's numbered settings take in a name such as
    # GIT_CONFIG_VALUE_1_BACKUP too, which is not one of them (`git?/1`).
    not_git =
      if git == [],
        do: [],
        else: [
          "    (GIT_CONFIG_KEY_|GIT_CONFIG_VALUE_|GIT_CONFIG_KEY_*[!0-9]*|GIT_CONFIG_VALUE_*[!0-9]*) ;;\n"
        ]

    [
      "joseph_own=$(export -p | while IFS= read -r joseph_line; do\n",
      "  joseph_line=${joseph_line#export }\n",
      "  joseph_line=${joseph_line#declare -x }\n",
      "  joseph_line=${joseph_line%%=*}\n",
      "  case $joseph_line in\n",
      "    (*[!A-Za-z0-9_]*) ;;\n",
      not_git,
      "    (#{patterns}) printf '%s\\n' \"$joseph_line\" ;;\n",
      "  esac\n",
      "done)\n",
      "for joseph_line in $joseph_own; do unset \"$joseph_line\"; done\n",
      "unset joseph_own joseph_line\n",
      "unset ",
      Enum.join(@names ++ Enum.filter(server_only, &identifier?/1), " "),
      "\n"
    ]
  end

  defp identifier?(name), do: name =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
end
