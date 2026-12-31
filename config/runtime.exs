import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/joseph start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :joseph, JosephWeb.Endpoint, server: true
end

# The Unix socket that `joseph mcp` bridges connect to. Tests start their own
# listener, and dev uses a different directory so that it can run beside an
# installed service.
if config_env() != :test do
  runtime_dir = System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!()
  socket_dir = if config_env() == :prod, do: "joseph", else: "joseph-#{config_env()}"

  config :joseph, Joseph.MCP,
    socket:
      System.get_env("JOSEPH_MCP_SOCKET") || Path.join([runtime_dir, socket_dir, "mcp.sock"])
end

# The editor (Joseph.Editor): JOSEPH_EDITOR_SOCKET is the Unix socket an
# openvscode-server listens on, which the web app then serves to logged-in
# devices under /vscode. Without it there is no editor. The NixOS module's
# services.joseph.editor runs the server and sets this.
#
# JOSEPH_EDITOR_RESTART_FILE is a file the server writes when a device is
# logged out, to have the editor restarted (Joseph.Editor.Guard): whatever
# runs the editor watches it. The editor stays shut from the logout until
# the server sees another run of it, so without this file it stays shut
# until someone restarts it.
#
# JOSEPH_EDITOR_RUN_FILE is a file whose contents differ for each run of
# the editor, written by whatever starts it, best of all somewhere the
# server's user cannot write (the NixOS module has systemd write the
# unit's invocation ID as root). Without it the server tells one run from
# the next by the socket file, which a process of that user can change.
#
# JOSEPH_EDITOR_HOLD_FILE is where the server keeps the fact that the
# editor is shut, so that it is still shut after the server restarts:
# editor-hold in the runtime location unless set.
#
# JOSEPH_EDITOR_PREFERENCES_DIR is where the user's settings, shortcuts,
# tasks and snippets in the editor are kept, so that every browser has the
# same (Joseph.Editor.Preferences). Without it each browser has its own.
if config_env() != :test do
  case System.get_env("JOSEPH_EDITOR_SOCKET") do
    socket when socket in [nil, ""] ->
      :ok

    socket ->
      config :joseph, :editor,
        socket: socket,
        restart_file: System.get_env("JOSEPH_EDITOR_RESTART_FILE"),
        run_file: System.get_env("JOSEPH_EDITOR_RUN_FILE"),
        hold_file: System.get_env("JOSEPH_EDITOR_HOLD_FILE"),
        preferences_dir: System.get_env("JOSEPH_EDITOR_PREFERENCES_DIR")
  end
end

# JOSEPH_SSH_DESTINATION is where the workspaces overlay's terminal button
# has SSH log in, as user@host (Joseph.Workspaces.SshCommand). The NixOS
# module sets it to the service's user at its host. Without it, the
# command names the web app's host alone.
if config_env() != :test do
  case System.get_env("JOSEPH_SSH_DESTINATION") do
    dest when dest in [nil, ""] -> :ok
    dest -> config :joseph, :ssh_destination, dest
  end
end

# JOSEPH_GIT_JAIL is the path of bubblewrap (`bwrap`), in which the server
# runs the git commands that work on local files
# (Joseph.Workspaces.Git.Call). The NixOS module sets it. Without it they
# run outside a sandbox.
if config_env() != :test do
  case System.get_env("JOSEPH_GIT_JAIL") do
    jail when jail in [nil, ""] -> :ok
    jail -> config :joseph, :git_jail, jail
  end
end

# JOSEPH_GIT_HOSTS lists, with commas, the hosts the server's git may
# fetch from besides the public forges (Joseph.Workspaces.Git.Hosts). The
# NixOS module sets it from services.joseph.gitHosts.
if config_env() != :test do
  hosts =
    "JOSEPH_GIT_HOSTS"
    |> System.get_env("")
    |> String.split([",", " "], trim: true)

  if hosts != [], do: config(:joseph, :git_hosts, hosts)
end

# The Claude Code command, when it is not `claude` on the PATH: the NixOS
# module names the package's (services.joseph.claude.package).
if config_env() != :test do
  case System.get_env("JOSEPH_CLAUDE_COMMAND") do
    command when command in [nil, ""] -> :ok
    command -> config :joseph, Joseph.Harness.ClaudeCode, command: command
  end

  # The folder Claude Code keeps its sign-in in, when that is a folder of
  # its own (Joseph.Harness.ClaudeCode.login_dir/0). Every agent the
  # server starts is told to use it, and a sandboxed one is given it and
  # nothing else of Claude Code's folder.
  case System.get_env("JOSEPH_CLAUDE_LOGIN_DIR") do
    dir when dir in [nil, ""] -> :ok
    dir -> config :joseph, :claude_login_dir, dir
  end
end

# OpenAI's Codex CLI, GitHub Copilot CLI and OpenCode as harnesses beside
# Claude Code, `codex`, `copilot` and `opencode`. Each is offered when its
# command is named (JOSEPH_CODEX_COMMAND, JOSEPH_COPILOT_COMMAND,
# JOSEPH_OPENCODE_COMMAND) or is on the PATH (`codex`, `copilot`, `opencode`),
# unless JOSEPH_CODEX=0, JOSEPH_COPILOT=0 or JOSEPH_OPENCODE=0.
# JOSEPH_CODEX_MODELS, JOSEPH_CODEX_EFFORTS, JOSEPH_COPILOT_MODELS,
# JOSEPH_COPILOT_EFFORTS, JOSEPH_OPENCODE_MODELS and JOSEPH_OPENCODE_EFFORTS
# (names separated by commas) set the models and effort levels sessions may
# ask for; without them they are the ones each CLI lists for the account.
# JOSEPH_CODEX_SANDBOX, JOSEPH_CODEX_APPROVAL_POLICY and
# JOSEPH_CODEX_APPROVALS_REVIEWER set how Codex workers run (see
# Joseph.Harness.Codex), and JOSEPH_COPILOT_PERMISSIONS (allow-tools,
# allow-all or ask) how Copilot workers run, with force pushes refused unless
# JOSEPH_COPILOT_BLOCK_FORCE_PUSH=0 (see Joseph.Harness.Copilot).
# JOSEPH_OPENCODE_PERMISSIONS (auto or ask) sets how OpenCode workers run,
# with force pushes refused unless JOSEPH_OPENCODE_BLOCK_FORCE_PUSH=0 (see
# Joseph.Harness.OpenCode).
# Tests register their harnesses themselves.
if config_env() != :test do
  list = fn name ->
    case System.get_env(name) do
      value when value in [nil, ""] -> nil
      value -> value |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    end
  end

  # `default` leaves the setting to the harness.
  setting = fn name, default ->
    case System.get_env(name) do
      value when value in [nil, ""] -> default
      "default" -> nil
      value -> value
    end
  end

  # The command of an optional harness, or nil when it is turned off or
  # cannot be found.
  command = fn switch, variable, name ->
    if System.get_env(switch) not in ~w(0 false) do
      case System.get_env(variable) do
        command when command in [nil, ""] -> System.find_executable(name)
        command -> command
      end
    end
  end

  codex = command.("JOSEPH_CODEX", "JOSEPH_CODEX_COMMAND", "codex")
  copilot = command.("JOSEPH_COPILOT", "JOSEPH_COPILOT_COMMAND", "copilot")
  opencode = command.("JOSEPH_OPENCODE", "JOSEPH_OPENCODE_COMMAND", "opencode")

  if codex do
    config :joseph,
           Joseph.Harness.Codex,
           command: codex,
           models: list.("JOSEPH_CODEX_MODELS"),
           efforts: list.("JOSEPH_CODEX_EFFORTS"),
           sandbox: setting.("JOSEPH_CODEX_SANDBOX", "workspace-write"),
           approval_policy: setting.("JOSEPH_CODEX_APPROVAL_POLICY", "on-request"),
           approvals_reviewer: setting.("JOSEPH_CODEX_APPROVALS_REVIEWER", "auto_review")
  end

  # The folder that holds the sign-in sandboxed Codex agents share
  # (Joseph.Harness.Codex.login_dir/0): `auth.json`, and nothing else of
  # the user's.
  case System.get_env("JOSEPH_CODEX_LOGIN_DIR") do
    dir when dir in [nil, ""] -> :ok
    dir -> config :joseph, :codex_login_dir, dir
  end

  if copilot do
    config :joseph,
           Joseph.Harness.Copilot,
           command: copilot,
           models: list.("JOSEPH_COPILOT_MODELS"),
           efforts: list.("JOSEPH_COPILOT_EFFORTS"),
           permissions: setting.("JOSEPH_COPILOT_PERMISSIONS", "allow-tools"),
           block_force_push: System.get_env("JOSEPH_COPILOT_BLOCK_FORCE_PUSH") not in ~w(0 false)
  end

  if opencode do
    config :joseph,
           Joseph.Harness.OpenCode,
           command: opencode,
           models: list.("JOSEPH_OPENCODE_MODELS"),
           efforts: list.("JOSEPH_OPENCODE_EFFORTS"),
           permissions: setting.("JOSEPH_OPENCODE_PERMISSIONS", "auto"),
           block_force_push: System.get_env("JOSEPH_OPENCODE_BLOCK_FORCE_PUSH") not in ~w(0 false)
  end

  if codex || copilot || opencode do
    config :joseph,
           :harnesses,
           Enum.into(
             [
               codex && {"codex", Joseph.Harness.Codex},
               copilot && {"copilot", Joseph.Harness.Copilot},
               opencode && {"opencode", Joseph.Harness.OpenCode}
             ]
             |> Enum.filter(& &1),
             %{"claude-code" => Joseph.Harness.ClaudeCode}
           )
  end
end

# Data locations. JOSEPH_RUNTIME_DIR holds per-session files for harnesses,
# JOSEPH_SCRATCH_DIR holds scratch areas and JOSEPH_WORKSPACES_DIR holds git
# worktrees. JOSEPH_CONFIG_DIR holds the runtime configuration (AGENTS.md).
# JOSEPH_VAULT_DIR is the vault: what is worth keeping, such as named
# workspaces. Point a sync or backup tool at it.
#
# JOSEPH_REPOS lists the repositories tasks may work on, as name=path pairs
# separated by colons: shop=/srv/git/shop:joseph=/srv/git/joseph
#
# JOSEPH_REPO_MODES gives the git mode of any of them that should not have
# the default, as name=mode pairs separated by colons: joseph=branch:log=direct
# The modes are branch (every task on a branch of its own), direct (every
# task on the default branch, one at a time) and mixed (Joseph
# chooses for each task).
if config_env() != :test do
  name = if config_env() == :prod, do: "joseph", else: "joseph-#{config_env()}"
  runtime_dir = System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!()
  data_dir = System.get_env("XDG_DATA_HOME") || Path.expand("~/.local/share")

  config :joseph, :paths,
    runtime: System.get_env("JOSEPH_RUNTIME_DIR") || Path.join([runtime_dir, name, "sessions"]),
    scratch: System.get_env("JOSEPH_SCRATCH_DIR") || Path.join([data_dir, name, "scratch"]),
    workspaces:
      System.get_env("JOSEPH_WORKSPACES_DIR") || Path.join([data_dir, name, "workspaces"]),
    # What agents put out for the user to open, served at /files.
    files: System.get_env("JOSEPH_FILES_DIR") || Path.join([data_dir, name, "files"]),
    # What the user attached to messages, served at /uploads. It must stay
    # outside the workspaces, the scratch areas and every repository.
    uploads: System.get_env("JOSEPH_UPLOADS_DIR") || Path.join([data_dir, name, "uploads"]),
    config:
      System.get_env("JOSEPH_CONFIG_DIR") ||
        Path.join([System.get_env("XDG_CONFIG_HOME") || Path.expand("~/.config"), name]),
    vault: System.get_env("JOSEPH_VAULT_DIR") || Path.join([data_dir, name, "vault"]),
    # The home folders of tasks that run in the sandbox. It must stay
    # outside every other location, so that no task has another's home.
    sandboxes: System.get_env("JOSEPH_SANDBOXES_DIR") || Path.join([data_dir, name, "sandboxes"])

  # The sandbox for tasks (Joseph.Sandbox). JOSEPH_TASK_SANDBOX is the path
  # of bubblewrap: without it no task can be sandboxed, and one that the
  # policy says must be does not start. The policy's `sandbox` section says
  # which tasks.
  #
  # JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE names the file that holds the token a
  # sandboxed Claude Code signs in with (`claude setup-token` makes one)
  # when its sign-in has no folder of its own (JOSEPH_CLAUDE_LOGIN_DIR).
  # JOSEPH_SANDBOX_COPILOT_TOKEN_FILE names the file that holds the token a
  # sandboxed Copilot signs in with: a fine-grained personal access token
  # (github_pat_) with the Copilot Requests permission and nothing else.
  # JOSEPH_SANDBOX_OPENCODE_AUTH_FILE names the file that holds the sign-in
  # a sandboxed OpenCode imports at each start: what `opencode auth export`
  # printed, with API keys and GitHub Copilot's sign-in only.
  #
  # JOSEPH_SANDBOX_MEMORY_MAX is the most memory one sandbox may hold, as
  # systemd writes it (25%, 8G). Without it there is no limit. The total
  # for all sandboxes is the MemoryMax of the user's joseph-tasks.slice.
  # JOSEPH_SANDBOX_SCOPE is the systemd-run that makes the scope the limit
  # is set on, when it is not the one on the PATH.
  config :joseph, Joseph.Sandbox,
    command: System.get_env("JOSEPH_TASK_SANDBOX"),
    claude_token_file: System.get_env("JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE"),
    copilot_token_file: System.get_env("JOSEPH_SANDBOX_COPILOT_TOKEN_FILE"),
    opencode_auth_file: System.get_env("JOSEPH_SANDBOX_OPENCODE_AUTH_FILE"),
    memory_max: System.get_env("JOSEPH_SANDBOX_MEMORY_MAX"),
    scope: System.get_env("JOSEPH_SANDBOX_SCOPE")

  if repos = System.get_env("JOSEPH_REPOS") do
    modes =
      for pair <- String.split(System.get_env("JOSEPH_REPO_MODES") || "", ":", trim: true),
          into: %{} do
        case String.split(pair, "=", parts: 2) do
          [name, mode] when mode in ~w(branch direct mixed) ->
            {name, mode}

          _ ->
            raise "JOSEPH_REPO_MODES: #{inspect(pair)} is not name=mode, " <>
                    "where mode is branch, direct or mixed"
        end
      end

    paths =
      for pair <- String.split(repos, ":", trim: true),
          [name, path] <- [String.split(pair, "=", parts: 2)],
          into: %{},
          do: {name, Path.expand(path)}

    for {name, _mode} <- modes, not is_map_key(paths, name) do
      raise "JOSEPH_REPO_MODES names #{name}, which JOSEPH_REPOS does not list"
    end

    # A repository with no mode of its own has the policy's
    # `workspaces.git_mode`.
    config :joseph,
           :repos,
           Map.new(paths, fn {name, path} -> {name, %{path: path, mode: modes[name]}} end)
  end

  # What a message may carry. JOSEPH_UPLOAD_MAX_MB is the most megabytes in
  # one file and JOSEPH_UPLOAD_MAX_FILES the most files in one message.
  # JOSEPH_UPLOAD_TYPES lists the extensions that are taken, separated by
  # commas, such as .png,.jpg,.pdf; without it any type is taken.
  uploads =
    for {key, variable} <- [
          max_file_size: "JOSEPH_UPLOAD_MAX_MB",
          max_files: "JOSEPH_UPLOAD_MAX_FILES"
        ],
        value = System.get_env(variable),
        value != "" do
      case Integer.parse(value) do
        {number, ""} when number > 0 ->
          {key, if(key == :max_file_size, do: number * 1024 * 1024, else: number)}

        _ ->
          raise "#{variable}: #{inspect(value)} is not a whole number above 0"
      end
    end

  types =
    for type <- String.split(System.get_env("JOSEPH_UPLOAD_TYPES") || "", ",", trim: true),
        type = String.trim(type),
        type != "" do
      if String.match?(type, ~r/\A\.[A-Za-z0-9]+\z/),
        do: String.downcase(type),
        else: raise("JOSEPH_UPLOAD_TYPES: #{inspect(type)} is not an extension such as .png")
    end

  uploads = if types == [], do: uploads, else: [{:accept, types} | uploads]
  if uploads != [], do: config(:joseph, :uploads, uploads)

  # The limits on widgets (Joseph.Widgets), where the defaults are not
  # enough: JOSEPH_WIDGETS_MAX_COUNT widgets, JOSEPH_WIDGETS_MAX_SERIES_MB
  # in one series, JOSEPH_WIDGETS_MAX_WIDGET_MB in one widget and
  # JOSEPH_WIDGETS_MAX_TOTAL_MB in them all.
  widgets =
    for {key, variable, scale} <- [
          {:max_widgets, "JOSEPH_WIDGETS_MAX_COUNT", 1},
          {:max_series_bytes, "JOSEPH_WIDGETS_MAX_SERIES_MB", 1024 * 1024},
          {:max_widget_bytes, "JOSEPH_WIDGETS_MAX_WIDGET_MB", 1024 * 1024},
          {:max_total_bytes, "JOSEPH_WIDGETS_MAX_TOTAL_MB", 1024 * 1024}
        ],
        value = System.get_env(variable),
        value != "" do
      case Integer.parse(value) do
        {number, ""} when number > 0 -> {key, number * scale}
        _ -> raise "#{variable}: #{inspect(value)} is not a whole number above 0"
      end
    end

  if widgets != [], do: config(:joseph, :widgets, widgets)

  if cli = System.get_env("JOSEPH_CLI"), do: config(:joseph, :cli, cli)

  # The address push services may use to reach whoever runs this server:
  # mailto:you@example.com or an https URL. Some services refuse a
  # made-up one.
  if contact = System.get_env("JOSEPH_PUSH_CONTACT"),
    do: config(:joseph, :push_contact, contact)

  # Joseph's agent starts with the web server.
  # JOSEPH_COORDINATOR=0 turns that off.
  if System.get_env("JOSEPH_COORDINATOR") == "0",
    do: config(:joseph, :coordinator, autostart: false)

  # The zone a schedule is made in when no browser has reported one. It
  # is an IANA name, and it is not the machine's zone, which is never read.
  if zone = System.get_env("JOSEPH_DEFAULT_TIME_ZONE"),
    do: config(:joseph, :default_time_zone, zone)

  # The server reads how much of the Claude, ChatGPT and GitHub Copilot
  # plans' allowances is used (Joseph.Usage). JOSEPH_USAGE=0 turns that off: nothing is
  # collected and Claude Code agents get no status line command.
  if System.get_env("JOSEPH_USAGE") in ~w(0 false),
    do: config(:joseph, :usage, enabled: false)

  # How often the usage sources are asked, in whole minutes. The remote
  # sources are asked only while a harness has been active within
  # JOSEPH_USAGE_ACTIVE_WITHIN, every JOSEPH_USAGE_CLAUDE_EVERY,
  # JOSEPH_USAGE_CODEX_EVERY or JOSEPH_USAGE_COPILOT_EVERY then, and never
  # more often than their floors, which cannot be set below 15 minutes for
  # Claude or 5 for Codex and Copilot.
  usage_timing =
    for {var, key} <- [
          {"JOSEPH_USAGE_CLAUDE_EVERY", :claude_api_every},
          {"JOSEPH_USAGE_CLAUDE_FLOOR", :claude_api_floor},
          {"JOSEPH_USAGE_CODEX_EVERY", :codex_every},
          {"JOSEPH_USAGE_CODEX_FLOOR", :codex_floor},
          {"JOSEPH_USAGE_COPILOT_EVERY", :copilot_every},
          {"JOSEPH_USAGE_COPILOT_FLOOR", :copilot_floor},
          {"JOSEPH_USAGE_ACTIVE_WITHIN", :active_within},
          {"JOSEPH_USAGE_CODEX_IDLE", :app_server_idle}
        ],
        value = System.get_env(var) do
      case Integer.parse(value) do
        {minutes, ""} when minutes > 0 -> {key, :timer.minutes(minutes)}
        _ -> raise "#{var}: #{inspect(value)} is not a whole number of minutes above 0"
      end
    end

  if usage_timing != [], do: config(:joseph, :usage, usage_timing)

  # How long a page of the app counts as in use after it was last touched,
  # in seconds. No notification is pushed while one is in use.
  if window = System.get_env("JOSEPH_IDLE_WINDOW") do
    case Integer.parse(window) do
      {seconds, ""} when seconds > 0 ->
        config :joseph, :idle_window, :timer.seconds(seconds)

      _ ->
        raise "JOSEPH_IDLE_WINDOW: #{inspect(window)} is not a whole number of seconds above 0"
    end
  end

  # The ranges the tailnet gives addresses from, separated by commas, when
  # they are not Tailscale's own. An address the Android app reports for
  # adb is taken only inside them (Joseph.Phone.Adb).
  if tailnet = System.get_env("JOSEPH_TAILNET") do
    ranges = tailnet |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    for range <- ranges do
      with [base, bits] <- String.split(range, "/"),
           {:ok, _ip} <- :inet.parse_strict_address(String.to_charlist(base)),
           {_bits, ""} <- Integer.parse(bits) do
        :ok
      else
        _ -> raise "JOSEPH_TAILNET: #{inspect(range)} is not a range such as 100.64.0.0/10"
      end
    end

    config :joseph, :phone, tailnet: ranges
  end

  # Whose address is the phone's is the server's own finding, never the
  # app's word (Joseph.Phone.Tailnet). JOSEPH_PHONE_ADDRESSES names the
  # phone's addresses outright, separated by commas. Without it the
  # server asks the tailnet, with `tailscale status --json`, and
  # JOSEPH_TAILSCALE names that program when it is not on the PATH.
  if addresses = System.get_env("JOSEPH_PHONE_ADDRESSES") do
    addresses = addresses |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    for address <- addresses do
      if Joseph.Phone.Tailnet.parse(address) == :error,
        do: raise("JOSEPH_PHONE_ADDRESSES: #{inspect(address)} is not an IP address")
    end

    config :joseph, :phone, addresses: addresses
  end

  if tailscale = System.get_env("JOSEPH_TAILSCALE") do
    config :joseph, :phone, tailscale: tailscale
  end

  # The adb program `joseph phone adb-connect` runs, when it is not the
  # `adb` on the PATH. The command is told it with the address, because
  # an agent's shell is not given the server's settings
  # (Joseph.ServerEnv).
  if adb = System.get_env("JOSEPH_ADB") do
    config :joseph, :phone, adb: adb
  end

  # Dictation (docs/dictation.md). JOSEPH_WHISPER_URL is whisper-server's
  # address on loopback; without it there is no microphone button.
  # services.joseph.dictation in the NixOS module sets all of these.
  dictation =
    [
      whisper_url: System.get_env("JOSEPH_WHISPER_URL"),
      llm_url: System.get_env("JOSEPH_LLM_URL"),
      llm_restart_file: System.get_env("JOSEPH_LLM_RESTART_FILE"),
      whisper_restart_file: System.get_env("JOSEPH_WHISPER_RESTART_FILE"),
      correction: System.get_env("JOSEPH_DICTATION_CORRECTION"),
      claude: System.get_env("JOSEPH_DICTATION_CLAUDE") in ~w(1 true),
      interim_url: System.get_env("JOSEPH_WHISPER_INTERIM_URL"),
      interim:
        case System.get_env("JOSEPH_DICTATION_INTERIM") do
          value when value in ~w(0 false) -> false
          _ -> nil
        end,
      interim_every:
        with value when is_binary(value) <- System.get_env("JOSEPH_DICTATION_INTERIM_EVERY"),
             {ms, ""} when ms >= 200 <- Integer.parse(value) do
          ms
        else
          _ -> nil
        end,
      max_seconds:
        with value when is_binary(value) <- System.get_env("JOSEPH_DICTATION_MAX_SECONDS"),
             {seconds, ""} when seconds > 0 <- Integer.parse(value) do
          seconds
        else
          _ -> nil
        end,
      # The end of speech (Joseph.Dictation.Turn): joseph-voice's address,
      # and whether its verdicts are acted on ("on"), only logged
      # ("shadow", the default) or not asked for ("off").
      turn_url: System.get_env("JOSEPH_VOICE_URL"),
      turn:
        case System.get_env("JOSEPH_DICTATION_TURN") do
          value when value in ~w(on shadow off) -> value
          _ -> nil
        end
    ]
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)

  config :joseph, :dictation, dictation

  # Reading aloud (Joseph.Speech): joseph-speech's address, the names of its
  # voices with commas between them, and the one that reads until another
  # is chosen in the settings.
  config :joseph, :speech,
    url: System.get_env("JOSEPH_SPEECH_URL"),
    voices: String.split(System.get_env("JOSEPH_SPEECH_VOICES") || "", ",", trim: true),
    voice: System.get_env("JOSEPH_SPEECH_VOICE")

  # The quick lane (Joseph.QuickAnswers): short answers to a request
  # spoken at a locked phone. services.joseph.dictation.quick sets these.
  # It is off unless JOSEPH_QUICK is 1. The addresses of the outside
  # services are fixed in the code and are no setting, so that none can
  # send the key or a place anywhere else. The place is optional: the
  # weather is for where the phone is, and for this one when the phone
  # cannot say.
  quick_number = fn name, low, high ->
    with value when is_binary(value) <- System.get_env(name),
         {number, ""} when number >= low and number <= high <- Float.parse(value) do
      number
    else
      _ -> nil
    end
  end

  quick =
    [
      enabled: System.get_env("JOSEPH_QUICK") in ~w(1 true),
      answers:
        case System.get_env("JOSEPH_QUICK_ANSWERS") do
          value when value in ~w(local anthropic) -> value
          _ -> nil
        end,
      model: System.get_env("JOSEPH_QUICK_MODEL"),
      # The file is read at each request and its contents are kept
      # nowhere: not in the configuration and not in a log.
      key_file: System.get_env("JOSEPH_QUICK_KEY_FILE"),
      place: System.get_env("JOSEPH_QUICK_PLACE"),
      latitude: quick_number.("JOSEPH_QUICK_LATITUDE", -90, 90),
      longitude: quick_number.("JOSEPH_QUICK_LONGITUDE", -180, 180)
    ]
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)

  config :joseph, :quick_answers, quick

  # Subscriptions (Joseph.Subscriptions): the topics a subscription may
  # listen to, separated by commas, and the MQTT broker. The broker must
  # be on this machine; the password is read from a file.
  # services.joseph.subscriptions in the NixOS module sets all of these.
  subscription_topics =
    (System.get_env("JOSEPH_SUBSCRIPTION_TOPICS") || "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

  mqtt =
    [
      url: System.get_env("JOSEPH_MQTT_URL"),
      username: System.get_env("JOSEPH_MQTT_USERNAME"),
      password_file: System.get_env("JOSEPH_MQTT_PASSWORD_FILE"),
      client_id: System.get_env("JOSEPH_MQTT_CLIENT_ID")
    ]
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)

  # The ceilings on notifications an hour, which a subscription's file
  # cannot raise: for each subscription, and for all of them together.
  subscription_rates =
    [
      max_rate: System.get_env("JOSEPH_SUBSCRIPTION_MAX_RATE"),
      total_rate: System.get_env("JOSEPH_SUBSCRIPTION_TOTAL_RATE")
    ]
    |> Enum.flat_map(fn {key, value} ->
      case Integer.parse(value || "") do
        {count, ""} when count > 0 -> [{key, count}]
        _ -> []
      end
    end)

  config :joseph,
         :subscriptions,
         [topics: subscription_topics, mqtt: mqtt] ++ subscription_rates
end

# `joseph mcp`, `joseph signal` and `joseph permission` run from the release
# with JOSEPH_CLI_COMMAND set. They only talk to the server's socket, so
# they need none of what follows.
if config_env() == :prod and System.get_env("JOSEPH_CLI_COMMAND") == nil do
  database_path =
    System.get_env("DATABASE_PATH") ||
      raise """
      environment variable DATABASE_PATH is missing.
      For example: /var/lib/joseph/joseph.db
      """

  config :joseph, Joseph.Repo,
    database: database_path,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "5")

  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  # The address and port the web app listens on: this machine only, unless
  # JOSEPH_LISTEN_ADDRESS says otherwise. Who can reach it is up to the
  # user's network setup.
  port = String.to_integer(System.get_env("PORT") || "4000")

  {:ok, ip} =
    (System.get_env("JOSEPH_LISTEN_ADDRESS") || "127.0.0.1")
    |> String.to_charlist()
    |> :inet.parse_address()

  # PHX_HOST is the name browsers use for the app. JOSEPH_ORIGINS lists
  # further origins that may open its sockets, separated by commas, for
  # when it is reached by more than one address:
  # https://joseph.example,http://localhost:4000,//10.0.0.5
  #
  # An origin is matched exactly, scheme, host and port
  # (JosephWeb.Origins). One written without a scheme or a port, as
  # PHX_HOST is, takes those of the address browsers use (JOSEPH_URL).
  host = System.get_env("PHX_HOST") || "localhost"

  # JOSEPH_URL is the address browsers use when that differs from the
  # address the server listens on, as it does behind a proxy that handles
  # HTTPS: https://joseph.example. Login links are made from it.
  public =
    case System.get_env("JOSEPH_URL") do
      nil ->
        [host: host, port: port, scheme: "http"]

      url ->
        %URI{scheme: scheme, host: url_host, port: url_port} = URI.parse(url)
        [host: url_host, port: url_port, scheme: scheme]
    end

  origins =
    (System.get_env("JOSEPH_ORIGINS") || "") |> String.split(",", trim: true)

  config :joseph, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :joseph, :origins, Enum.uniq(["//" <> host | origins])

  config :joseph, JosephWeb.Endpoint,
    url: public,
    http: [ip: ip, port: port],
    # The sockets are held to the rule the editor is: an origin of the
    # app's own exactly, never a host name on any port.
    check_origin: {JosephWeb.Origins, :allowed?, []},
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :joseph, JosephWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://hexdocs.pm/plug/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :joseph, JosephWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
