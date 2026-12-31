# NixOS module for the Joseph server.
#
#   services.joseph.enable = true;
#
# Workers run on the host as `services.joseph.user`, with that user's
# tools and logins. To give them yours, set `user` to your own account.
# They get the unit's environment without the server's own variables
# (the secrets the start script exports and every setting below;
# `Joseph.ServerEnv`), which is not a boundary: they share the server's
# user.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:

let
  cfg = config.services.joseph;
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;

  # The variables of the server's own that an operator could put in
  # `environment`: Joseph.ServerEnv's prefixes and names
  # (test/joseph/server_env_test.exs checks that both lists match), and
  # the names the operator has made the server's alone. The editor's
  # terminal is not given them.
  serverOwnPrefixes = [
    "JOSEPH_"
    "PHX_"
    "RELEASE_"
  ];
  serverOwnNames = [
    "SECRET_KEY_BASE"
    "RELEASE_COOKIE"
    "DATABASE_PATH"
    "PORT"
    "POOL_SIZE"
    "DNS_CLUSTER_QUERY"
    "BINDIR"
    "ROOTDIR"
    "EMU"
    "PROGNAME"
    "INVOCATION_ID"
    "JOURNAL_STREAM"
    "LOG_NAMESPACE"
    "SYSTEMD_EXEC_PID"
    "NOTIFY_SOCKET"
    "LISTEN_PID"
    "LISTEN_PIDFDID"
    "LISTEN_FDS"
    "LISTEN_FDNAMES"
    "WATCHDOG_PID"
    "WATCHDOG_USEC"
    "CREDENTIALS_DIRECTORY"
    "RUNTIME_DIRECTORY"
    "STATE_DIRECTORY"
    "CACHE_DIRECTORY"
    "LOGS_DIRECTORY"
    "CONFIGURATION_DIRECTORY"
    "MEMORY_PRESSURE_WATCH"
    "MEMORY_PRESSURE_WRITE"
    "IO_PRESSURE_WATCH"
    "IO_PRESSURE_WRITE"
    "CPU_PRESSURE_WATCH"
    "CPU_PRESSURE_WRITE"
    "FDSTORE"
    "PIDFILE"
    "MAINPID"
    "MAINPIDFDID"
    "MANAGERPID"
    "MANAGERPIDFDID"
    "DEBUG_INVOCATION"
    "SERVICE_RESULT"
    "EXIT_CODE"
    "EXIT_STATUS"
    "MONITOR_SERVICE_RESULT"
    "MONITOR_EXIT_CODE"
    "MONITOR_EXIT_STATUS"
    "MONITOR_INVOCATION_ID"
    "MONITOR_UNIT"
    "TRIGGER_UNIT"
    "TRIGGER_PATH"
    "TRIGGER_TIMER_REALTIME_USEC"
    "TRIGGER_TIMER_MONOTONIC_USEC"
  ];

  # serverOnlyEnvironment, and what `environment` lists itself in the
  # variable the option sets, split as Joseph.ServerEnv.server_only/0 does.
  serverOnly = lib.unique (
    cfg.serverOnlyEnvironment
    ++ lib.filter (name: lib.isString name && name != "") (
      builtins.split "[, \t\n]+" (cfg.environment.JOSEPH_SERVER_ONLY_ENV or "")
    )
  );
  serverOwn =
    name:
    lib.any (prefix: lib.hasPrefix prefix name) serverOwnPrefixes
    || lib.elem name serverOwnNames
    || lib.elem name serverOnly;

  # `environment` as the editor gets it. Git takes settings from numbered
  # variables and exits with an error when one is missing, so when one of
  # them is the server's own the others are numbered afresh, as
  # Joseph.ServerEnv.git_settings/1 does for agents.
  editorEnvironment =
    let
      env = cfg.environment;
      isGit = name: builtins.match "GIT_CONFIG_(COUNT|(KEY|VALUE)_[0-9]+)" name != null;
      count = env.GIT_CONFIG_COUNT or "";
      slot =
        n:
        let
          key = "GIT_CONFIG_KEY_${toString n}";
          value = "GIT_CONFIG_VALUE_${toString n}";
        in
        lib.optional (n < lib.toIntBase10 count && env ? ${key} && env ? ${value}) {
          key = env.${key};
          value = env.${value};
          own = serverOwn key || serverOwn value;
        };
      slots = n: if slot n == [ ] then [ ] else slot n ++ slots (n + 1);
      kept =
        if serverOwn "GIT_CONFIG_COUNT" || builtins.match "[0-9]+" count == null then
          [ ]
        else
          lib.filter (setting: !setting.own) (slots 0);
      renumbered = lib.optionalAttrs (kept != [ ]) (
        {
          GIT_CONFIG_COUNT = toString (lib.length kept);
        }
        // lib.mergeAttrsList (
          lib.imap0 (n: setting: {
            "GIT_CONFIG_KEY_${toString n}" = setting.key;
            "GIT_CONFIG_VALUE_${toString n}" = setting.value;
          }) kept
        )
      );
    in
    if lib.any isGit serverOnly then
      lib.filterAttrs (name: _value: !serverOwn name && !isGit name) env // renumbered
    else
      lib.filterAttrs (name: _value: !serverOwn name) env;

  # The same, as the editor's start script hands it to `env`. systemd
  # takes no variable whose name is not a plain one, and neither does this.
  # In a unit systemd reads `%%` as a percent sign, so the script is given
  # one too, and the server and the editor get the same value.
  editorVariables = lib.mapAttrs (_name: builtins.replaceStrings [ "%%" ] [ "%" ]) (
    lib.filterAttrs (name: _value: builtins.match "[A-Za-z_][A-Za-z0-9_]*" name != null) editorEnvironment
  );

  # The variables with a specifier in them (`%t`, `%h`), which systemd
  # fills in for the server's unit and the script cannot.
  editorSpecifiers = lib.attrNames (
    lib.filterAttrs (
      name: value: editorVariables ? ${name} && lib.hasInfix "%" (builtins.replaceStrings [ "%%" ] [ "" ] value)
    ) editorEnvironment
  );

  # The editor's Unix socket: in a runtime folder of joseph-editor.service
  # that only the server's user can enter.
  editorSocket = "/run/joseph-editor/editor.sock";

  # The file the server writes to have the editor restarted
  # (Joseph.Editor.Guard), in the server's own runtime folder, and the
  # file it keeps there while the editor is shut, so that a restart of
  # the server does not open it.
  editorRestartFile = "/run/joseph/editor-restart";
  editorHoldFile = "/run/joseph/editor-hold";

  # What tells one run of the editor from the next: the unit's invocation
  # ID, which systemd makes afresh for every start. It is written by root
  # into a folder of root's, so the server's user cannot forge the run
  # file itself. That user still owns the hold file and can restart the
  # server, so this does not stop someone with a shell as that user, a
  # terminal of the editor included, from opening the editor again: the
  # login is the boundary (see Joseph.Editor.Guard).
  #
  # The script runs as root, so it is given nothing of the operator's:
  # the unit has no `environment` of the module's (the editor's variables
  # are set by its start script, which runs as the server's user), and
  # `env -i` takes away what systemd adds. The ID comes as its one
  # argument, and a missing or empty one fails the start.
  editorRunDir = "/run/joseph-editor-run";
  editorRunFile = "${editorRunDir}/id";
  editorRunScript = pkgs.writeShellScript "joseph-editor-run" ''
    set -eu
    umask 022
    id="''${1:?no invocation ID}"
    ${pkgs.coreutils}/bin/install -d -m 0755 -o root -g root ${editorRunDir}
    printf '%s\n' "$id" > ${editorRunDir}/.id.new
    ${pkgs.coreutils}/bin/mv -f ${editorRunDir}/.id.new ${editorRunFile}
  '';

  # The harness CLIs and gh, where they are set: on the PATH of the server,
  # its agents and the editor's terminal, and with `installHarnesses` on
  # the system's too.
  harnessPackages =
    lib.optional (cfg.claude.package != null) cfg.claude.package
    ++ lib.optional (cfg.codex.enable && cfg.codex.package != null) cfg.codex.package
    ++ lib.optional (cfg.copilot.enable && cfg.copilot.package != null) cfg.copilot.package
    ++ lib.optional (cfg.opencode.enable && cfg.opencode.package != null) cfg.opencode.package
    ++ lib.optional (cfg.gh.package != null) cfg.gh.package;

  # services.joseph.nginx: the proxy's upstream. A server on every address
  # is reached over the loopback of the same family, since one on `::` may
  # not take IPv4.
  upstreamHost =
    if cfg.listenAddress == "0.0.0.0" then
      "127.0.0.1"
    else if cfg.listenAddress == "::" then
      "[::1]"
    else if lib.hasInfix ":" cfg.listenAddress then
      "[${cfg.listenAddress}]"
    else
      cfg.listenAddress;

  loopback =
    builtins.elem cfg.listenAddress [
      "localhost"
      "::1"
    ]
    || lib.hasPrefix "127." cfg.listenAddress;

  # Whether nginx listens for HTTPS on the virtual host, worked out as
  # NixOS's nginx module picks the listeners. An ACME certificate alone
  # does not make it. The host's own `listen` entries are used as they
  # stand. Without them NixOS adds HTTPS listeners only for onlySSL,
  # forceSSL or addSSL, and then only for the lines of
  # services.nginx.defaultListen that do not say `ssl = false`, or for
  # each listen address when there are no such lines.
  vhost = config.services.nginx.virtualHosts.${cfg.host};
  appLocation = vhost.locations."/";
  unloggedLocation = path: {
    proxyPass = lib.mkDefault (proxyPassUnder path appLocation.proxyPass);
    proxyWebsockets = lib.mkDefault appLocation.proxyWebsockets;
    recommendedProxySettings = lib.mkDefault appLocation.recommendedProxySettings;
    basicAuth = lib.mkDefault appLocation.basicAuth;
    basicAuthFile = lib.mkDefault appLocation.basicAuthFile;
    # A host that answers for the app itself, as for maintenance, answers
    # for these addresses too.
    return = lib.mkDefault appLocation.return;
    extraConfig = lib.mkMerge [
      (lib.mkDefault (withoutErrorLog appLocation.extraConfig))
      (lib.mkDefault ''
        access_log off;
        error_log /dev/null;
      '')
    ];
  };
  # The app's `proxy_pass` for a location at `path`. When the address has
  # a path of its own, even a lone `/` at the end, nginx puts that
  # path in place of the location's, so `/vscode/x` would reach the
  # server as `/x`. The location's path is added to it then. An address
  # with a variable in it is used as it is written in every location.
  proxyPassUnder =
    path: target:
    let
      unix = builtins.match "[a-z]+://unix:[^:]*(:(.*))?" target;
      plain = builtins.match "[a-z]+://[^/]*(.*)" target;
      own =
        if unix != null then
          lib.elemAt unix 1
        else if plain != null then
          lib.head plain
        else
          "";
    in
    if target == null || lib.hasInfix "$" target || own == null || own == "" then
      target
    else
      target + lib.removePrefix "/" path;
  # The locations whose addresses are kept out of nginx's logs, and those
  # of them where a host's own extraConfig, which takes the place of the
  # module's, leaves one of the two settings out.
  unloggedPaths = [ "/login/link/" ] ++ lib.optional cfg.editor.enable "/vscode/";
  loggedPaths = lib.filter (
    path:
    let
      text = vhost.locations.${path}.extraConfig;
    in
    !(lib.hasInfix "access_log off" text && lib.hasInfix "error_log" text)
  ) unloggedPaths;
  # nginx's settings without the `error_log` ones. The text is read a word
  # at a time, as nginx reads it: the name in a comment or a value is not
  # the setting, and a `;` in quotes does not end one.
  withoutErrorLog =
    text:
    let
      comment = "#[^\n]*";
      quoted = "\"([^\"\\]|\\.)*\"|'([^'\\]|\\.)*'";
      variable = "[$][{][^}]*[}]";
      bare = "(${variable}|\\.|[^[:space:];{}\"'#\\])(${variable}|\\.|[^[:space:];{}\\])*";
      parts = builtins.split "(${comment}|${quoted}|${bare}|[;{}])" text;
      # `begins` is whether a setting's name comes next, and `dropping`
      # whether this is part of an `error_log`.
      step =
        state: part:
        let
          word = if lib.isString part then part else lib.head part;
          kept = state // {
            text = state.text + word;
          };
        in
        if state.dropping then
          state // { dropping = lib.isString part || word != ";"; }
        else if lib.isString part || lib.hasPrefix "#" word then
          kept
        else if state.begins && lib.elem word [ "error_log" "\"error_log\"" "'error_log'" ] then
          state // { dropping = true; }
        else
          kept // { begins = lib.elem word [ ";" "{" "}" ]; };
    in
    (lib.foldl' step {
      text = "";
      begins = true;
      dropping = false;
    } parts).text;
  nginxDefaultListen = config.services.nginx.defaultListen;
  vhostTls =
    if vhost.listen != [ ] then
      lib.any (listen: listen.ssl) vhost.listen
    else if !(vhost.onlySSL || vhost.forceSSL || vhost.addSSL) then
      false
    else if nginxDefaultListen != [ ] then
      lib.any (listen: listen.ssl == null || listen.ssl) nginxDefaultListen
    else
      (if vhost.listenAddresses != [ ] then vhost.listenAddresses else config.services.nginx.defaultListenAddresses) != [ ];

  # Whether nginx has a read timeout for the app's location, from that
  # location, the virtual host or every virtual host, where the host has
  # changed services.nginx.proxyTimeout from its 60 seconds. The module's
  # own is the location's, and a host's extraConfig there replaces it.
  nginxReadTimeout =
    lib.any (lib.hasInfix "proxy_read_timeout") [
      (vhost.locations."/".extraConfig or "")
      vhost.extraConfig
      config.services.nginx.commonHttpConfig
      config.services.nginx.appendHttpConfig
    ]
    || (config.services.nginx.recommendedProxySettings && config.services.nginx.proxyTimeout != "60s");

  # A repository is given as a path, or as a set with a path and a mode.
  repoPath = repo: if builtins.isAttrs repo then repo.path else repo;
  repoMode = repo: if builtins.isAttrs repo then repo.mode else null;

  repos = lib.concatStringsSep ":" (
    lib.mapAttrsToList (name: repo: "${name}=${repoPath repo}") cfg.repos
  );

  repoModes = lib.concatStringsSep ":" (
    lib.mapAttrsToList (name: repo: "${name}=${repoMode repo}") (
      lib.filterAttrs (_: repo: repoMode repo != null) cfg.repos
    )
  );

  repoOptions = types.submodule {
    options = {
      path = mkOption {
        type = types.path;
        description = ''
          The path of a checkout of the repository that the user can write
          to, such as `<paths.workspaces>/<name>/repo`, so that one folder
          holds the repository and its task worktrees. Tasks on the direct
          lane work in this checkout itself, so under `direct` and `mixed`
          keep it on the default branch and clean.
        '';
      };
      mode = mkOption {
        type = types.nullOr (
          types.enum [
            "branch"
            "direct"
            "mixed"
          ]
        );
        default = null;
        example = "direct";
        description = ''
          How tasks work on the repository.

          `branch`: every task gets a branch of its own in a worktree of
          the checkout, pushes the branch and, unless
          `workspaces.repo_finish` says otherwise, opens a pull request. Tasks
          cannot work on the default branch. Use it for a repository
          whose changes should all be reviewed.

          `direct`: every task works on the default branch, one task at a
          time, in the checkout at `path` itself. Before each task starts
          the server checks that the checkout is on the default branch
          with nothing uncommitted and nothing the remote lacks, and then
          fast-forwards it to the remote; anything else stops the task and
          leaves the checkout untouched. The task commits and pushes to
          the default branch, with no pull request. Use it for a
          repository where each piece of work builds on the last, such as
          a log. The repository needs a remote.

          `mixed`: both, and Joseph chooses for each task. A
          task gets a branch of its own unless Joseph asks for
          the default branch.

          `null` leaves it to `workspaces.git_mode` in Joseph's
          AGENTS.md, which is `mixed` unless set.
        '';
      };
    };
  };

  dictation = cfg.dictation;
  localModel = dictation.enable && dictation.correction.backend == "local";
  interim = dictation.enable && dictation.interim.enable;
  turn = dictation.enable && dictation.turn.enable;

  # joseph-voice needs Python with numpy and onnxruntime and nothing else.
  voicePython = pkgs.python3.withPackages (ps: [
    ps.numpy
    ps.onnxruntime
  ]);

  speech = cfg.speech;
  speechPython = import ./speech/python.nix { inherit pkgs; };
  speechUrl = "http://127.0.0.1:${toString speech.port}";
  # Piper looks for a voice's configuration beside its model.
  voiceFile =
    name: voice:
    "${
      pkgs.linkFarm "joseph-speech-${name}" {
        "voice.onnx" = voice.model;
        "voice.onnx.json" = voice.config;
      }
    }/voice.onnx";

  # A whisper-server, and a request after it starts that compiles the
  # shaders before the first dictation needs them.
  whisperServer = package: model: port: extraArgs: {
    ExecStart = utils.escapeSystemdExecArgs (
      [
        "${package}/bin/whisper-server"
        "--model"
        model
        "--host"
        "127.0.0.1"
        "--port"
        (toString port)
        "--threads"
        (toString dictation.threads)
      ]
      ++ extraArgs
    );
    ExecStartPost = utils.escapeSystemdExecArgs [
      "${pkgs.curl}/bin/curl"
      "-sf"
      "-o"
      "/dev/null"
      "--retry"
      "60"
      "--retry-connrefused"
      "--retry-delay"
      "1"
      "-F"
      "file=@${silence}"
      "-F"
      "response_format=json"
      "http://127.0.0.1:${toString port}/inference"
    ];
    TimeoutStartSec = 300;
  };

  # One second of silence, 16 kHz mono 16-bit, for whisper-server's warm-up.
  silence = pkgs.runCommand "joseph-silence.wav" { } ''
    {
      printf 'RIFF\x24\x7d\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00'
      printf '\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00data\x00\x7d\x00\x00'
      head -c 32000 /dev/zero
    } > $out
  '';

  # What both engines share: their own user, loopback only, the GPU's
  # render node and nothing else of /dev (joseph-llm under ROCm adds
  # /dev/kfd), and Mesa's compiled shaders kept
  # in the cache directory, so a restart does not compile them again
  # (8.5 s for whisper large-v3-turbo on a Radeon 680M).
  engine = name: {
    DynamicUser = true;
    SupplementaryGroups = lib.optional dictation.gpu "render";
    PrivateDevices = !dictation.gpu;
    DevicePolicy = "closed";
    DeviceAllow = lib.optional dictation.gpu "char-drm rw";
    CacheDirectory = name;
    Environment = [
      "XDG_CACHE_HOME=%C/${name}"
      "MESA_SHADER_CACHE_DIR=%C/${name}/mesa"
    ];
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateUsers = false;
    NoNewPrivileges = true;
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectKernelLogs = true;
    ProtectControlGroups = true;
    ProtectClock = true;
    ProtectHostname = true;
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_INET6"
      "AF_UNIX"
    ];
    IPAddressAllow = [ "localhost" ];
    IPAddressDeny = "any";
    Restart = "on-failure";
    RestartSec = 5;
    Nice = 5;
  };

  # Shell for the start script. It adds the list Nix made to
  # JOSEPH_SERVER_ONLY_ENV, which an EnvironmentFile that sets the variable
  # replaces. With refuse=yes it stops at a name that only such a file
  # made private but that `environment` gives the editor, whose
  # environment Nix worked out without knowing. `set -f` keeps a name from
  # being taken as a pattern.
  serverOnlyBaked = lib.concatStringsSep "," serverOnly;
  editorNames = lib.optionals cfg.editor.enable (lib.attrNames editorEnvironment);
  editorGit = lib.any (name: builtins.match gitSlot name != null) editorNames;
  # One of git's numbered settings, as Joseph.ServerEnv.git?/1 has it, for
  # Nix and for bash's =~. A shell pattern such as GIT_CONFIG_VALUE_[0-9]*
  # would take in GIT_CONFIG_VALUE_1_BACKUP too.
  gitSlot = "GIT_CONFIG_(COUNT|(KEY|VALUE)_[0-9]+)";
  gitSlotRegex = lib.escapeShellArg "^${gitSlot}$";
  serverOnlyUnion = ''
    baked=${lib.escapeShellArg serverOnlyBaked}
    git_slot=${gitSlotRegex}
    added="''${JOSEPH_SERVER_ONLY_ENV-}"
    set -f
    for own_name in ''${added//,/ }; do
      case ",$baked," in *",$own_name,"*) continue ;; esac
      case "$own_name" in
        ${lib.concatMapStringsSep " | " lib.escapeShellArg (editorNames ++ [ " " ])})
          given=yes ;;
        *)
          if [[ "$own_name" =~ $git_slot ]]; then given=${if editorGit then "yes" else "no"}; else given=no; fi ;;
      esac
      if [ "''${refuse-}" = yes ] && [ "$given" = yes ]; then
        echo "joseph: JOSEPH_SERVER_ONLY_ENV in an EnvironmentFile names $own_name, which services.joseph.environment gives the editor's terminal too. Add $own_name to services.joseph.serverOnlyEnvironment." >&2
        exit 1
      fi
    done
    set +f
    JOSEPH_SERVER_ONLY_ENV="$baked,$added"
    JOSEPH_SERVER_ONLY_ENV="''${JOSEPH_SERVER_ONLY_ENV#,}"
    JOSEPH_SERVER_ONLY_ENV="''${JOSEPH_SERVER_ONLY_ENV%,}"
    export JOSEPH_SERVER_ONLY_ENV
  '';

  # Agents take their environment from the tmux server, which outlives the
  # service and keeps the environment it was started with. At each start
  # this copies into it the variables agents get, and removes the others
  # it holds, so sessions started afterwards have what a new tmux server
  # would give them. Sessions already running keep theirs.
  #
  # The start script runs it just before it starts the release, with the
  # environment it gives the release: the values and the list of private
  # names are the server's own, from the one reading of the unit and its
  # EnvironmentFile that systemd made for that process, so tmux and the
  # server cannot be told different things. A script of its own in
  # ExecStartPost would be given a reading of its own, and would run while
  # the server starts its first agents. An EnvironmentFile's variables
  # are among those copied and override Nix's as they do for the server.
  # Those that are the server's own stay out: serverOwnPrefixes and
  # serverOwnNames, and the names in JOSEPH_SERVER_ONLY_ENV, which the
  # start script has joined (serverOnlyUnion). With one of git's numbered
  # settings private, none of the set is copied, as in
  # Joseph.ServerEnv.own?/2: the agent's launcher gives it the others.
  # PATH stays out too, since tmux gives a new session the PATH of
  # whoever starts it, which is the server.
  #
  # tmux's client gets only what it needs to find the server, since the
  # unit's environment holds the server's secrets, and the values go to it
  # over a pipe, since any user can read a command line. They are written
  # in octal, which tmux reads as it stands whatever is in them. Each tmux
  # command has 10 seconds, so a tmux server that does not answer holds
  # up the start by no more than that.
  tmuxEnvironment = pkgs.writeShellScript "joseph-tmux-environment" ''
    mapfile -d "" -t joseph_unit < <(${pkgs.coreutils}/bin/env -0)
    private=",''${JOSEPH_SERVER_ONLY_ENV//[[:space:]]/,},"

    # The client has what the server's own tmux client has of these
    # (Joseph.Harness.Tmux runs it with Joseph.ServerEnv.child/1): each one
    # that is set and not private. So a private TMUX_TMPDIR stays out, and
    # the client looks for the tmux server where the server's does.
    keep=()
    for name in HOME PATH TMUX_TMPDIR; do
      case "$private" in *",$name,"*) continue ;; esac
      if [ -n "''${!name+x}" ]; then keep+=("$name=''${!name}"); fi
    done
    tmux() {
      ${pkgs.coreutils}/bin/timeout 10 ${pkgs.coreutils}/bin/env -i "''${keep[@]}" ${lib.getExe pkgs.tmux} -L joseph "$@"
    }

    git_slot=${gitSlotRegex}
    private_git=no
    IFS=, read -ra private_names <<< "$private"
    for name in "''${private_names[@]}"; do
      if [[ "$name" =~ $git_slot ]]; then private_git=yes; fi
    done
    for_agents() {
      case "$1" in
        ${lib.concatMapStringsSep " | " (prefix: "${prefix}*") serverOwnPrefixes}) return 1 ;;
        ${lib.concatStringsSep " | " serverOwnNames}) return 1 ;;
        PATH | PWD | OLDPWD | SHLVL | _ | TMUX | TMUX_PANE) return 1 ;;
      esac
      if [[ "$1" =~ $git_slot ]] && [ "$private_git" = yes ]; then return 1; fi
      case "$private" in *",$1,"*) return 1 ;; esac
    }
    octal() {
      printf '%s' "$1" | ${pkgs.coreutils}/bin/od -An -v -to1 |
        ${pkgs.coreutils}/bin/tr -d '\n' | ${pkgs.coreutils}/bin/tr ' ' '\\'
    }

    identifier='^[A-Za-z_][A-Za-z0-9_]*$'
    commands=
    declare -A copied=()
    for entry in "''${joseph_unit[@]}"; do
      name="''${entry%%=*}"
      if [[ "$name" =~ $identifier ]] && for_agents "$name"; then
        copied["$name"]=1
        commands+="set-environment -g -- $name \"$(octal "''${entry#*=}")\""$'\n'
      fi
    done

    # Earlier versions kept a list here of the names they had copied.
    if [ -n "''${STATE_DIRECTORY-}" ]; then ${pkgs.coreutils}/bin/rm -f "$STATE_DIRECTORY/tmux-environment"; fi

    # Without a tmux server there is nothing to copy into, and the server
    # is about to start one with these variables. One that is there and
    # does not answer (`timeout` gives 124) is another matter.
    tmux has-session 2>/dev/null
    case $? in
      0) ;;
      124)
        echo "joseph: tmux did not answer, so it keeps the variables it had and may still log its commands" >&2
        exit 1
        ;;
      *) exit 0 ;;
    esac

    # tmux logs each command it runs with its arguments, those of a
    # sourced file too, and agents can read the log. So before it is given
    # a value it is told to keep no log. The next command drops what the
    # log holds, such as the values an earlier version of this script
    # copied. Without that no value is copied, but what agents are not to
    # get any more still goes, since that takes names only.
    status=0
    if ! tmux set-option -s message-limit 0; then
      echo "joseph: tmux did not turn off its message log, so it is given no values" >&2
      commands=
      status=1
    fi

    # What tmux holds and agents are not to get any more goes: what an
    # earlier start copied, what a script of the host's copied, and what
    # the tmux server took from the server that started it, such as the
    # numbered git settings Joseph.ServerEnv.child/1 gives it when one of
    # them is private. Each is named by what tmux holds now, so nothing is
    # missed for want of a list. A value over several lines can make a
    # line that looks like a name; such a name is copied or else goes,
    # which is right whether tmux has it or not.
    if held=$(tmux show-environment -g 2>/dev/null); then
      while IFS= read -r line; do
        name="''${line%%=*}"
        case "$name" in PATH | PWD | OLDPWD | SHLVL | _ | TMUX | TMUX_PANE) continue ;; esac
        if [[ "$line" == *=* && "$name" =~ $identifier ]] && [ -z "''${copied["$name"]-}" ]; then
          commands+="set-environment -g -u -- $name"$'\n'
        fi
      done <<< "$held"
    else
      echo "joseph: tmux did not say what it holds; variables agents are not to get any more stay in it" >&2
    fi

    if ! printf '%s' "$commands" | tmux source-file -; then
      echo "joseph: tmux did not take the variables for agents; tasks started now get the ones it had" >&2
    fi
    exit "$status"
  '';

  start = pkgs.writeShellScript "joseph-start" ''
    set -eu
    umask 077

    # Made once and kept: the key that signs sessions and agents' tokens,
    # and the cookie the release wants when distribution is on.
    secret() {
      if [ ! -s "$STATE_DIRECTORY/$1" ]; then
        head -c 48 /dev/urandom | base64 | tr -d '\n' > "$STATE_DIRECTORY/$1"
      fi
      cat "$STATE_DIRECTORY/$1"
    }

    ${
      if cfg.secretKeyBaseFile == null then
        ''SECRET_KEY_BASE="$(secret secret_key_base)"''
      else
        ''SECRET_KEY_BASE="$(cat ${lib.escapeShellArg cfg.secretKeyBaseFile})"''
    }
    # The release's start script puts the cookie on the command line of the
    # Erlang runtime, where any process on the host can read it. With
    # distribution off nothing checks it, so it need be no secret then. The
    # values looked at are the ones the release is about to read: an
    # EnvironmentFile on the unit can turn distribution on, and Nix does
    # not see what is in one. Flags for the Erlang runtime can turn it on
    # too, whatever RELEASE_DISTRIBUTION says. They are not read for which
    # they are, so with any at all and distribution off the cookie is a new
    # random one for this start alone: one read from the command line is of
    # no use once the server stops. The kept cookie is given only when
    # distribution is on, for `joseph remote` and `joseph rpc` to use.
    erl_flags=
    for name in "''${!ERL_@}" ELIXIR_ERL_OPTIONS RELEASE_VM_ARGS; do
      case "$name" in
        ERL_*FLAGS | ELIXIR_ERL_OPTIONS | RELEASE_VM_ARGS) erl_flags="$erl_flags''${!name-}" ;;
      esac
    done
    if [ "''${RELEASE_DISTRIBUTION-}" != none ]; then
      RELEASE_COOKIE="$(secret release_cookie)"
    elif [ -n "$erl_flags" ]; then
      RELEASE_COOKIE="$(head -c 48 /dev/urandom | base64 | tr -d '\n')"
    else
      RELEASE_COOKIE=none
    fi
    export SECRET_KEY_BASE RELEASE_COOKIE

    # The names that are the server's alone (Joseph.ServerEnv.server_only/0),
    # those Nix knows with those an EnvironmentFile adds.
    refuse=yes
    ${serverOnlyUnion}

    # The variables agents get, into a tmux server that is running
    # (tmuxEnvironment above), before the release can start an agent.
    ${tmuxEnvironment} || echo "joseph: the variables for agents were not copied into tmux" >&2

    # The MQTT broker's password, which systemd hands over as a credential
    # (services.joseph.subscriptions.mqtt.passwordFile).
    if [ -n "''${CREDENTIALS_DIRECTORY:-}" ] && [ -e "$CREDENTIALS_DIRECTORY/mqtt-password" ]; then
      export JOSEPH_MQTT_PASSWORD_FILE="$CREDENTIALS_DIRECTORY/mqtt-password"
    fi

    # Agents get what the user would have in a login shell.
    export PATH="$PATH:$HOME/.nix-profile/bin:/etc/profiles/per-user/$USER/bin:/run/wrappers/bin:/run/current-system/sw/bin"

    mkdir -p ${
      lib.escapeShellArgs [
        cfg.paths.scratch
        cfg.paths.workspaces
        cfg.paths.files
        cfg.paths.uploads
        cfg.paths.vault
        (dirOf cfg.paths.database)
      ]
    } "$RELEASE_TMP"
    ${lib.optionalString cfg.sandbox.enable ''
      mkdir -p -m 0700 ${lib.escapeShellArg cfg.paths.sandboxes}
    ''}

    exec ${cfg.package}/bin/joseph start
  '';
in
{
  options.services.joseph = {
    enable = mkEnableOption "Joseph, an agent that delegates work to sessions";

    package = mkOption {
      type = types.package;
      description = "The Joseph package.";
    };

    user = mkOption {
      type = types.str;
      default = "joseph";
      description = ''
        The user the server and every agent run as. Agents have this user's
        tools, files and logins. The default is an account made for
        Joseph; name your own account to let agents work as you.
      '';
    };

    group = mkOption {
      type = types.str;
      default = "joseph";
      description = "The group the server runs as.";
    };

    listenAddress = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = ''
        The address the web app listens on. Every page needs a logged-in
        browser, but the app speaks plain HTTP, so open it only to a
        network you trust or put a proxy that handles HTTPS in front.
      '';
    };

    port = mkOption {
      type = types.port;
      default = 4000;
      description = "The port the web app listens on.";
    };

    host = mkOption {
      type = types.str;
      default = "localhost";
      description = "The host name browsers use to reach the web app.";
    };

    url = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "https://joseph.example";
      description = ''
        The address browsers use for the web app, when that is not
        `http://<host>:<port>`: for example behind a reverse proxy that
        handles HTTPS. Login links and the addresses of tasks' files
        areas are made from it.
      '';
    };

    sshDestination = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "garth@joseph.example";
      description = ''
        Where the command copied by the workspaces overlay's terminal
        button logs in over SSH, as `user@host`. The default is the
        service's user at `host`.
      '';
    };

    origins = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "https://joseph.example"
        "http://localhost:4000"
        "//10.0.0.5"
      ];
      description = ''
        Further origins that may open the web app's sockets, for when it
        is reached at more than one address. An origin is matched
        exactly, scheme, host and port; one written without a scheme or
        a port takes those of `url`. A page opened at an address that is
        neither `url` nor listed here loads and then cannot connect.
      '';
    };

    paths = {
      database = mkOption {
        type = types.path;
        default = "/var/lib/joseph/joseph.db";
        description = "The SQLite database file.";
      };
      scratch = mkOption {
        type = types.path;
        default = "/var/lib/joseph/scratch";
        description = "Where the scratch areas of tasks are made.";
      };
      workspaces = mkOption {
        type = types.path;
        default = "/var/lib/joseph/workspaces";
        description = ''
          Where the git worktrees of tasks are made, each at
          `<workspaces>/<repo>/worktrees/<branch>-<id>`. A good place for
          each listed checkout too, at `<workspaces>/<repo>/repo`.
        '';
      };
      files = mkOption {
        type = types.path;
        default = "/var/lib/joseph/files";
        description = ''
          Where each session's files area is made: what its agent puts out
          for the user to open. The web app serves it at `/files`.
        '';
      };
      uploads = mkOption {
        type = types.path;
        default = "/var/lib/joseph/uploads";
        description = ''
          Where the files the user attaches to messages are kept, each in
          a folder of its own. The web app serves them at `/uploads` and
          gives their paths to agents. It must be outside `workspaces`,
          `scratch` and every repository, so that a task cannot commit an
          attachment by accident. It is not part of the vault: back it up
          yourself if you want the attachments kept.
        '';
      };
      vault = mkOption {
        type = types.path;
        default = "/var/lib/joseph/vault";
        description = ''
          The vault: what is worth keeping (named workspaces, artefacts,
          schedules, Joseph's memory, widgets, and dictation's glossary and
          the words it has learned), each kind in a folder of its own. Point
          a sync or backup tool at it.
        '';
      };
      config = mkOption {
        type = types.path;
        default = "/var/lib/joseph/config";
        description = ''
          The runtime configuration folder, which holds Joseph's
          AGENTS.md. Point it at the `config/` folder of a writable
          checkout of your host repository, not at a copy in the Nix store.
        '';
      };
      sandboxes = mkOption {
        type = types.path;
        default = "/var/lib/joseph/sandboxes";
        description = ''
          Where the home folder of each task that runs in the sandbox is
          made (`sandbox.enable`), with its own `/tmp` beside it. It must
          be outside every other location here and every repository. It is
          removed with the task's other files, which is why the server is
          told of this folder with `sandbox.enable` off too: turning the
          sandbox off leaves the homes of earlier tasks to be removed. The
          folder itself is made only with `sandbox.enable` on.
        '';
      };
    };

    sandbox = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Whether tasks can be run in a sandbox. This alone changes
          nothing: the `sandbox` section of Joseph's AGENTS.md says which
          tasks run in one (`off` or `on`, by default, by kind of
          workspace or by repository), and which folders they are given
          beyond their own. A sandboxed task sees a home folder of its own
          in place of the user's, its own `/tmp`, its workspace, its files
          area and the Nix store, and not the rest of the server's data,
          the user's files or other tasks. When this is off and the policy
          says a task must be sandboxed, the task does not start and says
          why.
        '';
      };
      package = mkOption {
        type = types.package;
        default = pkgs.bubblewrap;
        defaultText = lib.literalExpression "pkgs.bubblewrap";
        description = "The bubblewrap that makes the sandbox.";
      };
      claudeTokenFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/run/secrets/joseph-claude-token";
        description = ''
          A file holding a token a sandboxed Claude Code signs in with,
          which `claude setup-token` makes, for a server whose sign-in
          has no folder of its own (`claude.loginDir`, which is the
          better way: a token cannot load the connectors of the account).
          A sandboxed task has no view of the user's own login, so with
          neither a Claude Code task that must be sandboxed does not
          start. Give a path as a string, so that the file is not copied
          into the Nix store, and make it readable by the user the server
          runs as and nobody else.
        '';
      };
      copilotTokenFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/run/secrets/joseph-copilot-token";
        description = ''
          A file holding the token a sandboxed GitHub Copilot CLI signs in
          with: a fine-grained personal access token of the user's GitHub
          account whose only permission is Copilot Requests, so it can
          ask Copilot and can do nothing to a repository. Only a token of
          that kind is taken (it begins `github_pat_`): the tokens `gh`
          and a classic personal access token give can open the user's
          repositories as well. A sandboxed task has no view of the user's
          own Copilot or GitHub login, so without the file a Copilot task
          that must be sandboxed does not start. docs/setup.md says how to
          make the token. Give a path as
          a string, so that the file is not copied into the Nix store, and
          make it readable by the user the server runs as and nobody else.
        '';
      };
      opencodeAuthFile = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/run/secrets/joseph-opencode-auth";
        description = ''
          A file holding the sign-in a sandboxed OpenCode starts with:
          what `opencode auth export` printed. OpenCode keeps its sign-ins
          in the database that holds its conversations, and a sandboxed
          task has a database of its own, so each start imports the file
          into it. Without the file an OpenCode task that must be
          sandboxed does not start. The file may hold API keys and GitHub
          Copilot's sign-in, which stay as they are. Any other account
          sign-in (ChatGPT, OpenCode Console, GitLab and the like) is
          renewed by replacing it, which would sign the user's own
          OpenCode out, so a file that holds one starts nothing.
          docs/setup.md says how to export the right ones. Give a path as
          a string, so that the file is not copied into the Nix store, and
          make it readable by the user the server runs as and nobody else.
        '';
      };
      memoryMax = mkOption {
        type = types.nullOr types.str;
        default = "25%";
        example = "8G";
        description = ''
          The memory one sandboxed task may hold, counted over everything
          it runs at once: a size such as `8G`, or a share of the
          machine's memory such as `25%` (systemd's `MemoryMax`). Each
          sandbox is started in a systemd scope of the user the server
          runs as, with no swap and room for 8192 processes and threads,
          and a program that takes the task past the limit is stopped
          while the rest of the task carries on. `memoryTotal` is the
          limit on all the tasks together. The module keeps that user's
          systemd manager running (lingering) while this is set. When the
          scope cannot be made, a task that must be sandboxed does not
          start and says why. `null` sets no limit, on one task or on all.
        '';
      };
      memoryTotal = mkOption {
        type = types.nullOr types.str;
        default = "60%";
        example = "24G";
        description = ''
          The memory all the sandboxed tasks may hold together, as
          `memoryMax` is written. Every sandbox's scope is in one slice of
          the user's systemd manager, `joseph-tasks.slice`, and this is
          that slice's `MemoryMax`. When the tasks reach it the kernel
          stops the program that holds the most among them, which may
          belong to another task than the one that asked for more. The
          tasks carry on, and the server and everything outside the
          sandboxes is left alone. `null` sets no limit on the total.
        '';
      };
    };

    repos = mkOption {
      type = types.attrsOf (types.either types.path repoOptions);
      default = { };
      example = lib.literalExpression ''
        {
          shop = "/home/garth/src/shop";
          joseph = {
            path = "/home/garth/src/joseph";
            mode = "branch";
          };
          notes = {
            path = "/home/garth/src/notes";
            mode = "direct";
          };
        }
      '';
      description = ''
        The repositories tasks may work on, by name. Each is a checkout
        the user can write to, given as its path, or as a set with the
        `path` and a `mode` that says how tasks work on the repository:
        `branch`, `direct` or `mixed`. A repository given as a path alone
        has the mode in `workspaces.git_mode` of Joseph's
        AGENTS.md, which is `mixed` unless set.
      '';
    };

    gitHosts = mkOption {
      type = types.listOf (types.strMatching "[A-Za-z0-9.:-]+");
      default = [ ];
      example = [ "git.example.com" ];
      description = ''
        Hosts the server's own git may fetch from, on top of github.com,
        gitlab.com, codeberg.org and bitbucket.org. The server fetches a
        repository's remote before it makes a task's worktree, and it
        refuses a remote on any other host, so a repository whose remote
        is on a host of your own needs that host here. Name it as the
        remote's address does: an SSH alias from `~/.ssh/config` is
        named as the alias.
      '';
    };

    secretKeyBaseFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = ''
        A file holding the key that signs browser sessions and agents'
        tokens, for use with sops-nix or agenix. When unset, a key is
        made on first start and kept in the state directory.
      '';
    };

    pushContact = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "mailto:you@example.com";
      description = ''
        The address push services may use to reach whoever runs this
        server, as a `mailto:` or `https:` address. Notifications are
        sent with it. Some push services refuse a made-up address, which
        is what is used when this is unset.
      '';
    };

    extraPackages = mkOption {
      type = types.listOf types.package;
      default = [ ];
      example = lib.literalExpression "[ pkgs.nodejs ]";
      description = "Packages added to the PATH of the server and its agents.";
    };

    installHarnesses = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether to put the packages of the harnesses that are turned on
        (`claude.package`, `codex.package`, `copilot.package`,
        `opencode.package`) and `gh.package` on the system PATH too, so
        that the user the server runs as can log in to each from a shell
        (`sudo -u joseph -i claude`, `codex login`, `gh auth login`) with
        the same build the server runs. They are at a low priority there:
        a command that the host installs in `environment.systemPackages`
        itself stays the one on the system PATH. They are on the PATH of
        the server and its agents either way.
      '';
    };

    gh = {
      package = mkOption {
        type = types.nullOr types.package;
        default = pkgs.gh;
        defaultText = lib.literalExpression "pkgs.gh";
        description = ''
          GitHub's CLI, on the PATH of the server and its agents. Workers
          open their pull requests with it, and the server looks up the
          address of a task's pull request with it.
          It must be logged in (`gh auth login`) as the user the server
          runs as. `null` leaves it to a `gh` on the user's own PATH.
        '';
      };
    };

    nginx = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Whether to put nginx in front of the web app, as the virtual
          host `host`, passing everything on to `listenAddress` and
          `port` with the websockets and timeouts the app needs. The
          certificate is yours to give, on
          `services.nginx.virtualHosts.<host>` (`enableACME` and
          `forceSSL`, or `onlySSL` with `sslCertificate` and
          `sslCertificateKey`), and so is opening port 443 in the
          firewall. Set `url` to the `https://` address too.
        '';
      };
    };

    claude = {
      package = mkOption {
        type = types.nullOr types.package;
        default = null;
        defaultText = lib.literalExpression "joseph.packages.\${system}.claude-code, from the flake's module; null in nix/module.nix alone";
        example = lib.literalExpression "pkgs.claude-code";
        description = ''
          The Claude Code package. It is added to the PATH of the server
          and its agents and is the command the harness runs. The flake's
          module sets it to the flake's `claude-code`, whose version is
          pinned (`nix/harnesses/default.nix`). `null` looks for
          `claude` on the PATH, the user's own profile included. Claude
          Code must be logged in (`claude`, then `/login`) as the user
          the server runs as.
        '';
      };
      loginDir = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/var/lib/joseph/claude-login";
        description = ''
          A folder that holds Claude Code's sign-in and nothing else. The
          server tells every agent it starts to keep the sign-in there
          (`CLAUDE_SECURESTORAGE_CONFIG_DIR`), and gives a sandboxed
          agent that folder and no other part of Claude Code's own, so
          that it has the account's sign-in without the conversations
          and settings beside it. The folder must exist, belong to the
          user the server runs as and be closed to others (mode 0700),
          and the folders above it must be closed to writing by anybody
          but root and that user, or a sandboxed Claude Code task does
          not start. Every other
          Claude Code that user runs must be given the same variable, or
          the copies of the sign-in fall out of step.
          docs/setup.md has the steps. `null` leaves the sign-in where
          Claude Code keeps it, and a sandboxed agent then needs
          `sandbox.claudeTokenFile`.
        '';
      };

      autoCompactWindow = mkOption {
        type = types.nullOr (
          types.addCheck types.int (n: n >= 100000)
          // {
            description = "integer of at least 100000";
          }
        );
        default = 233000;
        example = 300000;
        description = ''
          The auto-compact window, in tokens, for the Claude Code sessions
          the server starts, passed as `CLAUDE_CODE_AUTO_COMPACT_WINDOW`.
          Claude Code compacts a conversation when it reaches the window
          less 33000 tokens (20000 kept for the reply and a 13000 margin),
          so the default, 233000, compacts at about 200000. Claude Code
          2.1.331 sends no window for Opus 5.5 and Haiku 5.5, which then
          use their whole 1M window and compact at 967000. The smallest
          value Claude Code accepts is 100000. The variable overrides
          `autoCompactWindow` in every settings file, `/autocompact` and
          `--autocompact`. `null` sets nothing, which leaves Claude Code's
          own choice. A `CLAUDE_CODE_AUTO_COMPACT_WINDOW` in `environment`
          wins over this option.
        '';
      };

      guardRefusals = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Whether to load Claude Code's own guard for mods,
          `sec-default@builtin`, with a file of managed settings in
          `/etc/claude-code/managed-settings.d`. With the guard, a call to
          a connector that you refuse stays refused when a mod (a plugin
          that hooks into Claude Code itself) would allow it. Turn it on
          when the policy in AGENTS.md has `connectors`.

          Managed settings hold for every user of the machine, and the
          guard passes over some hooks of the mods they install, such as
          those on the system prompt. Hooks in settings files, skills and
          subagents work as before.
        '';
      };
    };

    codex = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether to offer OpenAI's Codex CLI as a harness, `codex`, beside
          Claude Code, for tasks and for Joseph itself. It is offered when
          `codex.package` is set or when `codex` is on the server's PATH,
          so a host without Codex works as before. Codex must be logged in
          (`codex login`) as the user the server runs as.
        '';
      };

      package = mkOption {
        type = types.nullOr types.package;
        default = null;
        defaultText = lib.literalExpression "joseph.packages.\${system}.codex, from the flake's module; null in nix/module.nix alone";
        example = lib.literalExpression "pkgs.codex";
        description = ''
          The Codex package. It is added to the PATH of the server and its
          agents and is the command the harness runs. The flake's module
          sets it to the flake's `codex`, whose version is pinned
          (`nix/harnesses/default.nix`). `null` looks for `codex` on the
          PATH.
        '';
      };

      models = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "gpt-6-luna"
          "gpt-5.6-luna"
        ];
        description = ''
          The models a Codex session may ask for. Left empty, they are the
          models Codex's own catalogue lists for the account it is logged
          in with. A name beginning `gpt-` or `codex-` is always accepted.
        '';
      };

      efforts = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "low"
          "medium"
          "high"
        ];
        description = ''
          The effort levels (`model_reasoning_effort`) a Codex session may
          ask for. Left empty, the levels the catalogue's models take.
        '';
      };

      loginDir = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/var/lib/joseph/codex-login";
        description = ''
          A folder that holds the sign-in sandboxed Codex agents use
          (`auth.json`) and nothing else. A sandboxed agent is given this
          folder and, to read, the user's Codex instructions, prompts and
          skills: not the user's settings, sign-in, conversations or
          history. Codex renews the sign-in there. The folder must exist,
          belong to the user the server runs as, be closed to everybody
          else (mode 0700) and be neither Codex's own folder nor
          `claude.loginDir`. It is filled once with `CODEX_HOME=<the
          folder> codex login`, and docs/setup.md has the steps. Agents
          outside the sandbox keep using the user's own sign-in. With
          `null`, a Codex task that must be sandboxed does not start.
        '';
      };

      sandbox = mkOption {
        type = types.nullOr (
          types.enum [
            "read-only"
            "workspace-write"
            "danger-full-access"
          ]
        );
        default = "workspace-write";
        description = ''
          The sandbox Codex workers run commands in. `workspace-write` lets
          them write to their working directory, their files folder and,
          in a git worktree, the repository's git folder, with network
          access. `null` leaves it to Codex's own configuration. Joseph's
          own agent is always `read-only`.
        '';
      };

      approvalPolicy = mkOption {
        type = types.nullOr (
          types.enum [
            "on-request"
            "never"
          ]
        );
        default = "on-request";
        description = "When a Codex worker asks for approval. `null` leaves it to Codex.";
      };

      approvalsReviewer = mkOption {
        type = types.nullOr (
          types.enum [
            "auto_review"
            "user"
          ]
        );
        default = "auto_review";
        description = ''
          Who decides a Codex worker's approval requests: Codex's automatic
          reviewer, which is its counterpart of Claude Code's auto mode, or
          `user`, which sends each one to the web app as a permission
          request. `null` leaves it to Codex.
        '';
      };
    };

    copilot = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether to offer GitHub Copilot CLI as a harness, `copilot`, beside
          Claude Code and Codex, for tasks and for Joseph itself. It is
          offered when `copilot.package` is set or when `copilot` is on the
          server's PATH, so a host without Copilot works as before. Copilot
          must be signed in (`copilot login`, or a `gh` sign-in it can use)
          as the user the server runs as.
        '';
      };

      package = mkOption {
        type = types.nullOr types.package;
        default = null;
        example = lib.literalExpression "pkgs.github-copilot-cli";
        description = ''
          The Copilot CLI package. It is added to the PATH of the server and
          its agents and is the command the harness runs. Left unset,
          `copilot` is looked for on the PATH. The flake has one to set it
          to, `joseph.packages.''${system}.github-copilot-cli`, whose
          version is pinned and whose licence, not a free one, the flake
          allows.
        '';
      };

      models = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "claude-sonnet-5.5"
          "gpt-5.6-luna"
        ];
        description = ''
          The models a Copilot session may ask for. Left empty, they are the
          models Copilot lists for the account it is signed in with.
        '';
      };

      efforts = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "low"
          "medium"
          "high"
        ];
        description = ''
          The effort levels (`--reasoning-effort`) a Copilot session may ask
          for. Left empty, the levels the account's models take.
        '';
      };

      permissions = mkOption {
        type = types.enum [
          "allow-tools"
          "allow-all"
          "ask"
        ];
        default = "allow-tools";
        description = ''
          How Copilot workers run. `allow-tools` lets them use every tool and
          address without asking, and asks before they reach a file outside
          their working directory, the system's temporary folder, their
          files folder, the folders of the files attached to the messages
          they have been given and, in a linked git worktree, the
          worktree's own git folder. These
          are Copilot's checks of the paths a tool names, not a sandbox: a
          shell command can still reach what the server's user can.
          `allow-all` asks about
          nothing. `ask` keeps Copilot's own rules, which ask before most
          edits and commands. Whatever Copilot asks goes to the web app as a
          permission request. Joseph's own agent has only the server's tools.
        '';
      };

      blockForcePush = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether Copilot workers are refused a force push, in every
          permission mode: `git push` with `--force`, `-f`,
          `--force-with-lease`, `--force-if-includes`, a refspec that
          begins with `+` or `--no-verify`, wherever the flag stands in the
          command, and, through git hooks set in the worker's environment,
          any push that would not fast-forward a remote branch, would
          change a remote tag or other ref that is not a branch, or would
          delete one. A worker set on getting round it can; protect the
          branches on the remote as well. The worker is told to push
          without force, or to ask.
        '';
      };
    };

    opencode = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether to offer OpenCode as a harness, `opencode`, beside Claude
          Code, Codex and Copilot, for tasks and for Joseph itself. It is
          offered when `opencode.package` is set or when `opencode` is on the
          server's PATH, so a host without OpenCode works as before. OpenCode
          must be signed in to at least one model provider (`opencode auth
          login`) as the user the server runs as.
        '';
      };

      package = mkOption {
        type = types.nullOr types.package;
        default = null;
        example = lib.literalExpression "pkgs.opencode";
        description = ''
          The OpenCode package. It is added to the PATH of the server and its
          agents and is the command the harness runs. Left unset, `opencode`
          is looked for on the PATH. The flake has one to set it to,
          `joseph.packages.''${system}.opencode`, whose version is pinned.
        '';
      };

      models = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "anthropic/claude-sonnet-5"
          "github-copilot/claude-haiku-5.5"
        ];
        description = ''
          The models an OpenCode session may ask for, named `provider/model`
          as OpenCode names them. Left empty, they are the models OpenCode
          lists for the providers it is signed in to.
        '';
      };

      efforts = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "low"
          "high"
        ];
        description = ''
          The effort levels an OpenCode session may ask for: the models'
          variants. Left empty, every variant the listed models take.
        '';
      };

      permissions = mkOption {
        type = types.enum [
          "auto"
          "ask"
        ];
        default = "auto";
        description = ''
          How OpenCode workers run. `auto` (OpenCode's `--auto`) allows
          whatever OpenCode's own rules do not refuse, which is nearly
          everything: there is no sandbox. `ask` keeps OpenCode's rules, and
          each question they raise goes to the web app as a permission
          request. Joseph's own agent has only the server's tools.
        '';
      };

      blockForcePush = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Whether OpenCode workers are refused a force push, in either
          permission mode, by the same checks as Copilot's (see
          `copilot.blockForcePush`). A worker set on getting round them can;
          protect the branches on the remote as well.
        '';
      };
    };

    speech = {
      enable = mkEnableOption ''
        reading Joseph's replies aloud in a voice made on this machine. It
        adds the unit `joseph-speech`, a small service on 127.0.0.1 that
        runs Piper on the CPU, and the web app and the Android app then
        play its sound. Without it nothing is read aloud, unless a device
        has been set to use a voice of its own. Piper is under the GPL,
        version 3 or later, and the default voice was made from recordings under
        CC BY-SA 4.0 (see NOTICE)'';

      voices = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              model = mkOption {
                type = types.path;
                description = "The voice's ONNX file.";
              };
              config = mkOption {
                type = types.path;
                description = "The voice's configuration, the `.onnx.json` that comes with it.";
              };
            };
          }
        );
        default = { };
        defaultText = lib.literalMD "`northern_english_male`, which stays when others are added";
        example = lib.literalExpression ''
          {
            alba = {
              model = pkgs.fetchurl {
                url = "https://huggingface.co/rhasspy/piper-voices/resolve/6f75de497640247e030d7607ac2a5fe335b6f8e9/en/en_GB/alba/medium/en_GB-alba-medium.onnx";
                hash = "sha256-...";
              };
              config = pkgs.fetchurl {
                url = "https://huggingface.co/rhasspy/piper-voices/resolve/6f75de497640247e030d7607ac2a5fe335b6f8e9/en/en_GB/alba/medium/en_GB-alba-medium.onnx.json";
                hash = "sha256-...";
              };
            };
          }
        '';
        description = ''
          The voices that can be chosen in the web app's settings, by name.
          Each is a Piper voice that reads through espeak-ng, as nearly all
          do. The names are letters, digits, `_` and `-`. Each voice has a
          licence of its own: read its `MODEL_CARD` first. All of them are
          kept in memory, up to about 600 MB for one of medium quality once
          it has read long lists.
        '';
      };

      voice = mkOption {
        type = types.str;
        default = "northern_english_male";
        description = "The voice that reads until another is chosen in the web app's settings.";
      };

      port = mkOption {
        type = types.port;
        default = 8785;
        description = "The port `joseph-speech` listens on, on 127.0.0.1.";
      };

      threads = mkOption {
        type = types.ints.positive;
        default = 4;
        description = "CPU threads each voice uses while it makes speech.";
      };
    };

    dictation = {
      enable = mkEnableOption ''
        dictation in the message box: speech to text with whisper.cpp,
        and a local model that checks doubtful corrections. See
        docs/dictation.md for the hardware it needs. It adds the units
        `joseph-whisper`, `joseph-whisper-interim` for live text and, with
        the local correction backend, `joseph-llm`. `turn.enable` adds
        `joseph-voice`
      '';

      gpu = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Run the engines on the GPU through Vulkan (or the local model
          through ROCm, with `correction.local.rocm`). This needs a GPU
          with a Vulkan 1.2 driver and sets `hardware.graphics.enable`.
          With `false` every engine runs on the CPU, Whisper about three
          times slower.
        '';
      };

      threads = mkOption {
        type = types.ints.positive;
        default = 4;
        description = "CPU threads for each engine.";
      };

      maxSeconds = mkOption {
        type = types.ints.positive;
        default = 120;
        description = "The longest dictation, in seconds.";
      };

      whisper = {
        package = mkOption {
          type = types.package;
          default = if dictation.gpu then pkgs.whisper-cpp-vulkan else pkgs.whisper-cpp;
          defaultText = lib.literalExpression "if gpu then pkgs.whisper-cpp-vulkan else pkgs.whisper-cpp";
          description = "The whisper.cpp package with `whisper-server`.";
        };
        model = mkOption {
          type = types.path;
          default = pkgs.fetchurl {
            name = "ggml-large-v3-turbo-q5_0.bin";
            url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin";
            hash = "sha256-OUIhcJzVrR9AxG5gMcphvOiJMebgiMGIKUxtWlX/p+I=";
          };
          defaultText = lib.literalMD "whisper large-v3-turbo, q5_0 (574 MB), pinned to a Hugging Face revision";
          description = "The Whisper model in ggml format.";
        };
        port = mkOption {
          type = types.port;
          default = 8781;
          description = "The port `whisper-server` listens on, on 127.0.0.1.";
        };
        extraArgs = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Further arguments for `whisper-server`.";
        };
      };

      interim = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Live text while the user speaks, from a second `whisper-server`
            with a small model (`joseph-whisper-interim`). It is only a
            preview: the final text still comes from `whisper.model`. With
            `false` the text comes only after the user stops.
          '';
        };
        model = mkOption {
          type = types.path;
          default = pkgs.fetchurl {
            name = "ggml-base.en.bin";
            url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-base.en.bin";
            hash = "sha256-oDd5yG3zMjB19eeWyyzlAp8A7Ihp7uP9+4l6/jbG0AI=";
          };
          defaultText = lib.literalMD "whisper base.en (148 MB), pinned to a Hugging Face revision";
          description = ''
            The Whisper model for live text. It runs about once a second
            while the user speaks, so it must be fast: base.en takes about
            0.2 s a pass on a Radeon 680M. small.en is more accurate and
            took 0.3 to 0.5 s, and holds up the final text a little more
            when a pass overlaps it.
          '';
        };
        every = mkOption {
          type = types.ints.between 200 10000;
          default = 1000;
          description = "Milliseconds of new audio between live passes.";
        };
        port = mkOption {
          type = types.port;
          default = 8783;
          description = "The port the live `whisper-server` listens on, on 127.0.0.1.";
        };
        extraArgs = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Further arguments for the live `whisper-server`.";
        };
      };

      turn = {
        enable = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Judge the end of speech in a dictation that a pause ends (the
            phone's assistant gesture) with a turn model, so that a
            finished sentence is sent sooner and a pause in the middle of
            one does not cut it off. It adds the unit `joseph-voice`, a
            small service on 127.0.0.1 that runs the model on the CPU.
            What the verdicts do is set by `mode`.
          '';
        };
        mode = mkOption {
          type = types.enum [
            "shadow"
            "on"
          ];
          default = "shadow";
          description = ''
            `shadow` works out a verdict at each pause and only logs it,
            with what the user did next, so that the model can be judged
            on real use before it changes anything: the dictation ends
            as it does without the model. `on` acts on the verdicts.
            The log lines begin `dictation turn:` and hold numbers and
            fixed words, never audio or text.
          '';
        };
        model = mkOption {
          type = types.path;
          default = pkgs.fetchurl {
            name = "smart-turn-v3.2-cpu.onnx";
            url = "https://huggingface.co/pipecat-ai/smart-turn-v3/resolve/f766f81d3cfdf7737ac64aad813d91bbfd56bf93/smart-turn-v3.2-cpu.onnx";
            hash = "sha256-K7AmMWsUpmBIanWxczzT+6uML9AxTcmve+SfjMqWfk8=";
          };
          defaultText = lib.literalMD "Smart Turn v3.2, the CPU build (8.7 MB), pinned to a Hugging Face revision";
          description = ''
            The turn model, an ONNX file that takes Whisper's log-mel
            features of the last eight seconds of audio (1 × 80 × 800)
            and gives the probability that the speaker has finished.
            Smart Turn v3.2 (BSD 2-Clause) takes about 25 ms a verdict on
            a Ryzen 7 7735HS.
          '';
        };
        port = mkOption {
          type = types.port;
          default = 8784;
          description = "The port `joseph-voice` listens on, on 127.0.0.1.";
        };
        threads = mkOption {
          type = types.ints.positive;
          default = 2;
          description = "CPU threads the turn model uses.";
        };
      };

      quick = {
        enable = mkOption {
          type = types.bool;
          default = false;
          description = ''
            Answer a short request spoken at the locked phone (the
            assistant gesture) on the lock screen, without an unlock and
            without Joseph: a sum, a conversion, the time, the date, the
            weather, or a question of general knowledge.
            Everything else waits for an unlock as before. The lane has
            no tools and reads no conversation, task, file or memory.
            General questions are sorted by the local correction model
            (`correction.backend = "local"`); without it only what the
            server computes and the weather are answered.
          '';
        };
        answers = mkOption {
          type = types.enum [
            "local"
            "anthropic"
          ];
          default = "local";
          description = ''
            What answers a question of general knowledge: `local`, the
            local correction model, or `anthropic`, Anthropic's API,
            which is sent a fixed instruction and the words of the
            request and nothing else. It needs `keyFile`.
          '';
        };
        model = mkOption {
          type = types.str;
          default = "claude-haiku-5-5";
          description = "The model asked when `answers` is `anthropic`.";
        };
        keyFile = mkOption {
          type = types.nullOr types.path;
          default = null;
          example = "/run/secrets/joseph-quick-anthropic-key";
          description = ''
            A file holding an Anthropic API key, for `answers =
            "anthropic"`, readable by the server's user. Give it as a
            path outside the Nix store (a string, or a secret from
            sops-nix or agenix). The server reads it at each request and
            never logs it. Agents run as the same user and can read it
            too, so use a key made for this with a spending limit.
          '';
        };
        place = {
          name = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "Leeds";
            description = ''
              Optional: the place the weather is for when the phone
              cannot say where it is, as it is said in the answer. The
              name is not sent anywhere.
            '';
          };
          latitude = mkOption {
            type = types.nullOr types.float;
            default = null;
            example = 53.8;
            description = ''
              The place's latitude. It is rounded to two decimal places,
              about a kilometre, and sent with the longitude to
              api.open-meteo.com, which is sent nothing else.
            '';
          };
          longitude = mkOption {
            type = types.nullOr types.float;
            default = null;
            example = -1.55;
            description = "The place's longitude.";
          };
        };
      };

      correction = {
        backend = mkOption {
          type = types.enum [
            "off"
            "matcher"
            "local"
          ];
          default = "local";
          description = ''
            How the transcript is corrected. `off` leaves Whisper's text
            as it is. `matcher` is the glossary
            matcher inside the server alone; `local` adds a small model
            under `llama-server` that answers yes or no on the matcher's
            doubtful candidates. Nothing leaves the machine either way.
          '';
        };

        claude = mkOption {
          type = types.bool;
          default = false;
          description = ''
            An extra pass through Claude, which sends the transcript and
            its context to Anthropic. Not built yet; it is off and stays
            off until it is.
          '';
        };

        local = {
          package = mkOption {
            type = types.package;
            default =
              if !dictation.gpu then
                pkgs.llama-cpp
              else if dictation.correction.local.rocm then
                pkgs.llama-cpp-rocm
              else
                pkgs.llama-cpp-vulkan;
            defaultText = lib.literalExpression "llama-cpp-rocm with gpu and rocm, llama-cpp-vulkan with gpu, else llama-cpp";
            description = "The llama.cpp package with `llama-server`.";
          };
          model = mkOption {
            type = types.path;
            default = pkgs.fetchurl {
              name = "Qwen3.5-4B-Q4_K_M.gguf";
              url = "https://huggingface.co/unsloth/Qwen3.5-4B-GGUF/resolve/e87f176479d0855a907a41277aca2f8ee7a09523/Qwen3.5-4B-Q4_K_M.gguf";
              hash = "sha256-AP55hv9fa0Y+YkVYIRRgSdtvkxNgOTinCADR+2nvEaQ=";
            };
            defaultText = lib.literalMD "Qwen3.5-4B, Q4_K_M (2.7 GB), pinned to a Hugging Face revision";
            description = "The instruction model in GGUF format.";
          };
          port = mkOption {
            type = types.port;
            default = 8782;
            description = "The port `llama-server` listens on, on 127.0.0.1.";
          };
          rocm = mkOption {
            type = types.bool;
            default = false;
            description = ''
              With `gpu`, run the local model with llama.cpp's ROCm build
              rather than Vulkan, for an AMD GPU, where it is recommended.
              On the Radeon 680M, Vulkan turned Qwen3.5-4B to NaN output
              after 15 to 140 requests, until a restart, and ROCm did not
              in 260. It adds about 2 GB to the store and gives the unit
              /dev/kfd. The 680M (gfx1035) is not on AMD's list for ROCm,
              but worked. Without `gpu` it is ignored, with a warning.
            '';
          };
          idleUnloadSeconds = mkOption {
            type = types.int;
            default = 900;
            description = ''
              Seconds without a request after which `llama-server` frees
              the model's memory (3.4 GB for the default model). Opening the
              microphone loads it again, which takes about 2 s. `-1` keeps
              it loaded.
            '';
          };
          extraArgs = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "Further arguments for `llama-server`.";
          };
        };
      };
    };

    editor = {
      enable = mkEnableOption ''
        VS Code in the browser for Joseph's workspaces (docs/setup.md,
        "Running the editor"). It runs openvscode-server as
        `joseph-editor.service`, as the server's user, on a Unix socket
        that only that user can open, and the web app serves it under
        `/vscode` to logged-in devices. The editor has a terminal, so a
        logged-in device gets a shell as that user, as it already has in
        a task's terminal. Logging a device out restarts the editor, which
        ends every terminal open in it. That ends what a terminal started
        in the ordinary way; it does not contain a process that left the
        unit's control group before the restart'';

      package = mkOption {
        type = types.package;
        default = pkgs.openvscode-server;
        defaultText = lib.literalExpression "pkgs.openvscode-server";
        description = ''
          The openvscode-server package. The version is whatever the
          host's nixpkgs has, so it changes only when that does.
          Extensions come from Open VSX, the package's own setting.
        '';
      };

      dataDir = mkOption {
        type = types.str;
        default = "/var/lib/joseph/editor";
        description = ''
          Where the editor keeps the extensions the user installs, and the
          server the user's settings, shortcuts, tasks and snippets for
          every browser (in `preferences`). Under the default, systemd
          makes it.
        '';
      };

      reconnectionGraceTime = mkOption {
        type = types.ints.positive;
        default = 900;
        description = ''
          How long, in seconds, the editor keeps a window's extension host
          for a browser that has gone away without closing it, in case it
          comes back (openvscode-server's `--reconnection-grace-time`,
          three hours when not set). A laptop that sleeps for longer has
          to reload the page. This does not end a terminal: one whose
          browser has gone runs until the editor restarts, which logging a
          device out makes it do.
        '';
      };

      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [
          "--log"
          "debug"
        ];
        description = "Further arguments for openvscode-server.";
      };
    };

    subscriptions = {
      topics = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "home/storage/alerts/ups" ];
        description = ''
          The MQTT topic filters a subscription in the vault's
          `subscriptions/` folder may listen to. Every filter a
          subscription names has to be within one of these, `+` and `#`
          included, or the subscription is not used. With none, no
          subscription is used (docs/configuration.md).
        '';
      };

      maxRate = mkOption {
        type = types.ints.positive;
        default = 12;
        description = ''
          The most notifications one subscription may send in an hour,
          or the most tasks it may ask for. A subscription's file can
          ask for fewer with `rate`, never more, so that a task writing
          to the vault cannot lift the limit.
        '';
      };

      totalRate = mkOption {
        type = types.ints.positive;
        default = 30;
        description = ''
          The most notifications all subscriptions together may send in
          an hour, so that many files on one topic cannot flood the
          devices.
        '';
      };

      mqtt = {
        url = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "unix:///run/mosquitto/joseph.sock";
          description = ''
            The MQTT broker, as `unix:///path` for a Unix socket or
            `mqtt://host:port`. It has to be on this machine (a Unix
            socket, a loopback address or `localhost`), since the
            connection is not encrypted. A Unix socket in a folder only
            the broker can write to is the safer choice: while the broker
            is down, any local user can listen on a loopback port and be
            sent the password. When unset, the server does not connect to
            a broker.
          '';
        };

        username = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "joseph";
          description = "The user the server logs in to the broker as.";
        };

        passwordFile = mkOption {
          type = types.nullOr (types.strMatching "/.*");
          default = null;
          example = "/run/secrets/mqtt-joseph-password";
          description = ''
            The absolute path, as a string, of a file holding that user's
            password, outside the Nix store, which everyone can read. A
            path in the store is refused. systemd reads the file and
            hands the server a copy as a credential.
          '';
        };

        clientId = mkOption {
          type = types.str;
          default = "joseph";
          description = ''
            The client ID the server connects with. Two clients with the
            same ID push each other off the broker.
          '';
        };
      };
    };

    serverOnlyEnvironment = mkOption {
      type = types.listOf (types.strMatching "[A-Za-z_][A-Za-z0-9_]*");
      default = [ ];
      example = [ "SERVICE_API_TOKEN" ];
      description = ''
        Names of further variables in the server's environment that are
        the server's alone: no agent, tmux server, editor terminal or
        other program the server starts gets them, as with the names that
        begin `JOSEPH_`, `PHX_` or `RELEASE_`. For a credential the server
        or a library it uses reads under a name of its own. The values
        come from `environment` or, for a secret that must stay out of the
        Nix store, from an `EnvironmentFile` on the unit
        (`systemd.services.joseph.serviceConfig.EnvironmentFile`). Sets
        `JOSEPH_SERVER_ONLY_ENV`; one that an `EnvironmentFile` sets adds
        to the list, and the service does not start while such a file
        names a variable that `environment` sets but this list does not.
        Agents started before the name was added keep what they had.
      '';
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = lib.literalExpression ''{ JOSEPH_DEFAULT_TIME_ZONE = "America/Toronto"; }'';
      description = ''
        Further environment variables for the server and its agents.
        Agents get them all except those whose names are the server's
        own, which begin `JOSEPH_`, `PHX_` or `RELEASE_` (the settings
        below among them) or are listed in `serverOnlyEnvironment`, so
        give a variable meant for tasks, such as `DOCKER_HOST` or a
        toolchain's, another name (`Joseph.ServerEnv`;
        docs/configuration.md). The editor's terminal gets the same.
        These have no option of their own: `JOSEPH_DEFAULT_TIME_ZONE`,
        the IANA zone a schedule is made in when no browser has reported
        one; `JOSEPH_IDLE_WINDOW`, the seconds a page of the app counts as
        in use after it was last touched (120), while which no
        notification is pushed; and `JOSEPH_UPLOAD_MAX_MB` (25),
        `JOSEPH_UPLOAD_MAX_FILES` (10) and `JOSEPH_UPLOAD_TYPES` (any
        type; extensions such as `.png,.pdf`), the limits on files
        attached to a message; and `JOSEPH_WIDGETS_MAX_COUNT` (100),
        `JOSEPH_WIDGETS_MAX_SERIES_MB` (1), `JOSEPH_WIDGETS_MAX_WIDGET_MB`
        (8) and `JOSEPH_WIDGETS_MAX_TOTAL_MB` (200), the limits on
        widgets; and `JOSEPH_USAGE` (`0` turns plan usage off) and the
        `JOSEPH_USAGE_*` timings in minutes. docs/configuration.md and
        docs/harnesses.md list them all.
      '';
    };
  };

  config = mkIf cfg.enable (
    lib.mkMerge [
      {
        users.users = mkIf (cfg.user == "joseph") {
          joseph = {
            isSystemUser = true;
            group = cfg.group;
            home = "/var/lib/joseph";
            shell = pkgs.bashInteractive;
          };
        };

        users.groups = mkIf (cfg.group == "joseph") { joseph = { }; };

        # `joseph login` for a person at a terminal. It talks to the server's
        # socket, which only the user the server runs as can open, so run it
        # as that user: `sudo -u joseph joseph login` with the default account.
        environment.systemPackages = [
          (pkgs.writeShellScriptBin "joseph" ''
            export JOSEPH_MCP_SOCKET="''${JOSEPH_MCP_SOCKET:-/run/joseph/mcp.sock}"
            exec ${cfg.package}/bin/joseph "$@"
          '')
        ]
        # For the logins. At a low priority, so that a `codex` or `gh` the
        # host installs itself stays the one its users get.
        ++ lib.optionals cfg.installHarnesses (map lib.lowPrio harnessPackages);

        systemd.services.joseph = {
          description = "Joseph";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];

          # jq is for the status line command that saves Claude Code's
          # plan usage (Joseph.Usage.ClaudeCode). bash is for the server's
          # git: with another sh it can give its sandbox only six of SSH's
          # configuration files (Joseph.Workspaces.Git.Call).
          path = [
            pkgs.bashInteractive
            pkgs.tmux
            pkgs.git
            pkgs.coreutils
            pkgs.jq
          ]
          ++ harnessPackages
          ++ cfg.extraPackages;

          environment = {
            PHX_SERVER = "true";
            PHX_HOST = cfg.host;
            PORT = toString cfg.port;
            JOSEPH_LISTEN_ADDRESS = cfg.listenAddress;
            JOSEPH_ORIGINS = lib.concatStringsSep "," cfg.origins;
            DATABASE_PATH = cfg.paths.database;
            JOSEPH_SCRATCH_DIR = cfg.paths.scratch;
            JOSEPH_WORKSPACES_DIR = cfg.paths.workspaces;
            JOSEPH_FILES_DIR = cfg.paths.files;
            JOSEPH_UPLOADS_DIR = cfg.paths.uploads;
            JOSEPH_VAULT_DIR = cfg.paths.vault;
            JOSEPH_CONFIG_DIR = cfg.paths.config;
            # Named with the sandbox off as well: the homes of tasks that
            # ran in it are still there, and are removed with their files.
            # Nothing is made there until the sandbox is on.
            JOSEPH_SANDBOXES_DIR = cfg.paths.sandboxes;
            JOSEPH_RUNTIME_DIR = "/run/joseph/sessions";
            JOSEPH_MCP_SOCKET = "/run/joseph/mcp.sock";
            JOSEPH_CLI = "${cfg.package}/bin/joseph";
            # The sandbox for the server's own git commands.
            JOSEPH_GIT_JAIL = lib.getExe pkgs.bubblewrap;
            JOSEPH_GIT_HOSTS = lib.concatStringsSep "," cfg.gitHosts;
            JOSEPH_REPOS = repos;
            JOSEPH_REPO_MODES = repoModes;
            RELEASE_TMP = "/run/joseph/release";
            RELEASE_DISTRIBUTION = "none";
            LANG = "C.UTF-8";
          }
          // lib.optionalAttrs cfg.sandbox.enable (
            {
              # The sandbox for tasks. Which tasks run in it is the
              # policy's to say (AGENTS.md).
              JOSEPH_TASK_SANDBOX = lib.getExe cfg.sandbox.package;
            }
            // lib.optionalAttrs (cfg.sandbox.claudeTokenFile != null) {
              JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE = cfg.sandbox.claudeTokenFile;
            }
            // lib.optionalAttrs (cfg.sandbox.copilotTokenFile != null) {
              JOSEPH_SANDBOX_COPILOT_TOKEN_FILE = cfg.sandbox.copilotTokenFile;
            }
            // lib.optionalAttrs (cfg.sandbox.opencodeAuthFile != null) {
              JOSEPH_SANDBOX_OPENCODE_AUTH_FILE = cfg.sandbox.opencodeAuthFile;
            }
            // lib.optionalAttrs (cfg.sandbox.memoryMax != null) {
              # Each sandbox starts in a scope of the user's systemd
              # manager, which holds the limit.
              JOSEPH_SANDBOX_MEMORY_MAX = cfg.sandbox.memoryMax;
              JOSEPH_SANDBOX_SCOPE = "${config.systemd.package}/bin/systemd-run";
            }
          )
          // lib.optionalAttrs (cfg.claude.loginDir != null) {
            JOSEPH_CLAUDE_LOGIN_DIR = cfg.claude.loginDir;
          }
          // lib.optionalAttrs (cfg.codex.loginDir != null) {
            JOSEPH_CODEX_LOGIN_DIR = cfg.codex.loginDir;
          }
          // lib.optionalAttrs (cfg.claude.package != null) {
            JOSEPH_CLAUDE_COMMAND = lib.getExe cfg.claude.package;
          }
          // (
            if cfg.codex.enable then
              {
                JOSEPH_CODEX_SANDBOX = if cfg.codex.sandbox == null then "default" else cfg.codex.sandbox;
                JOSEPH_CODEX_APPROVAL_POLICY =
                  if cfg.codex.approvalPolicy == null then "default" else cfg.codex.approvalPolicy;
                JOSEPH_CODEX_APPROVALS_REVIEWER =
                  if cfg.codex.approvalsReviewer == null then "default" else cfg.codex.approvalsReviewer;
              }
              // lib.optionalAttrs (cfg.codex.package != null) {
                JOSEPH_CODEX_COMMAND = lib.getExe cfg.codex.package;
              }
              // lib.optionalAttrs (cfg.codex.models != [ ]) {
                JOSEPH_CODEX_MODELS = lib.concatStringsSep "," cfg.codex.models;
              }
              // lib.optionalAttrs (cfg.codex.efforts != [ ]) {
                JOSEPH_CODEX_EFFORTS = lib.concatStringsSep "," cfg.codex.efforts;
              }
            else
              { JOSEPH_CODEX = "0"; }
          )
          // (
            if cfg.copilot.enable then
              {
                JOSEPH_COPILOT_PERMISSIONS = cfg.copilot.permissions;
                JOSEPH_COPILOT_BLOCK_FORCE_PUSH = if cfg.copilot.blockForcePush then "1" else "0";
              }
              // lib.optionalAttrs (cfg.copilot.package != null) {
                JOSEPH_COPILOT_COMMAND = lib.getExe cfg.copilot.package;
              }
              // lib.optionalAttrs (cfg.copilot.models != [ ]) {
                JOSEPH_COPILOT_MODELS = lib.concatStringsSep "," cfg.copilot.models;
              }
              // lib.optionalAttrs (cfg.copilot.efforts != [ ]) {
                JOSEPH_COPILOT_EFFORTS = lib.concatStringsSep "," cfg.copilot.efforts;
              }
            else
              { JOSEPH_COPILOT = "0"; }
          )
          // (
            if cfg.opencode.enable then
              {
                JOSEPH_OPENCODE_PERMISSIONS = cfg.opencode.permissions;
                JOSEPH_OPENCODE_BLOCK_FORCE_PUSH = if cfg.opencode.blockForcePush then "1" else "0";
              }
              // lib.optionalAttrs (cfg.opencode.package != null) {
                JOSEPH_OPENCODE_COMMAND = lib.getExe cfg.opencode.package;
              }
              // lib.optionalAttrs (cfg.opencode.models != [ ]) {
                JOSEPH_OPENCODE_MODELS = lib.concatStringsSep "," cfg.opencode.models;
              }
              // lib.optionalAttrs (cfg.opencode.efforts != [ ]) {
                JOSEPH_OPENCODE_EFFORTS = lib.concatStringsSep "," cfg.opencode.efforts;
              }
            else
              { JOSEPH_OPENCODE = "0"; }
          )
          // lib.optionalAttrs (cfg.pushContact != null) { JOSEPH_PUSH_CONTACT = cfg.pushContact; }
          // lib.optionalAttrs (cfg.url != null) { JOSEPH_URL = cfg.url; }
          // {
            JOSEPH_SSH_DESTINATION =
              if cfg.sshDestination != null then cfg.sshDestination else "${cfg.user}@${cfg.host}";
          }
          // lib.optionalAttrs (cfg.claude.autoCompactWindow != null) {
            CLAUDE_CODE_AUTO_COMPACT_WINDOW = toString cfg.claude.autoCompactWindow;
          }
          // cfg.environment
          // lib.optionalAttrs (serverOnly != [ ]) {
            JOSEPH_SERVER_ONLY_ENV = lib.concatStringsSep "," serverOnly;
          };

          serviceConfig = {
            ExecStart = start;
            User = cfg.user;
            Group = cfg.group;
            StateDirectory = "joseph";
            StateDirectoryMode = "0750";
            RuntimeDirectory = "joseph";
            RuntimeDirectoryMode = "0700";
            # Agents that outlive a restart still read their files here.
            RuntimeDirectoryPreserve = "yes";
            WorkingDirectory = "%S/joseph";
            Restart = "on-failure";
            RestartSec = 5;
            # Stopping the server leaves the agents running in tmux; the server
            # finds them again when it starts.
            KillMode = "process";
            # The agents and what they run are in this unit's cgroup. When
            # the kernel kills one of them for want of memory, systemd's
            # default is to stop the unit, which would be the server.
            OOMPolicy = "continue";
          };
        };
      }

      (lib.mkIf cfg.claude.guardRefusals {
        environment.etc."claude-code/managed-settings.d/50-joseph.json".text = builtins.toJSON {
          prependPlugins = [ "sec-default@builtin" ];
        };
      })

      (mkIf (cfg.sandbox.enable && cfg.sandbox.memoryMax != null) {
        # A sandbox's memory limit is held by a scope of the user's own
        # systemd manager, which has to be running when no one is logged in.
        users.users.${cfg.user}.linger = lib.mkDefault true;

        # Every sandbox's scope is in this slice (`Joseph.Sandbox.slice/0`),
        # so its limit is the one on all the sandboxed tasks together.
        systemd.user.slices.joseph-tasks = mkIf (cfg.sandbox.memoryTotal != null) {
          description = "Joseph's sandboxed tasks";
          sliceConfig.MemoryMax = cfg.sandbox.memoryTotal;
        };
      })

      {
        warnings =
          lib.optional
            (cfg.sandbox.enable && cfg.claude.loginDir == null && cfg.sandbox.claudeTokenFile == null)
            ''
              services.joseph.sandbox.enable is on with neither
              services.joseph.claude.loginDir nor services.joseph.sandbox.claudeTokenFile.
              A sandboxed task has no view of the user's own Claude Code login, so a
              Claude Code task that the policy says must be sandboxed will not start.
              docs/setup.md says how to give the sign-in a folder of its own.
            ''
          ++ lib.optional (cfg.sandbox.enable && cfg.codex.enable && cfg.codex.loginDir == null) ''
            services.joseph.sandbox.enable is on without services.joseph.codex.loginDir.
            A sandboxed task has no view of the user's own Codex login, so a Codex
            task that the policy says must be sandboxed will not start.
            docs/setup.md says how to make a sign-in for sandboxed tasks.
          ''
          ++
            lib.optional
              (cfg.sandbox.enable && cfg.copilot.enable && cfg.sandbox.copilotTokenFile == null)
              ''
                services.joseph.sandbox.enable is on without
                services.joseph.sandbox.copilotTokenFile. A sandboxed task has no view of
                the user's own Copilot or GitHub login, so a Copilot task that the policy
                says must be sandboxed will not start. docs/setup.md says how to make a
                token for sandboxed tasks.
              ''
          ++
            lib.optional
              (cfg.sandbox.enable && cfg.opencode.enable && cfg.sandbox.opencodeAuthFile == null)
              ''
                services.joseph.sandbox.enable is on without
                services.joseph.sandbox.opencodeAuthFile. A sandboxed task has no view of
                the user's own OpenCode sign-ins, so an OpenCode task that the policy says
                must be sandboxed will not start. docs/setup.md says how to export a
                sign-in for sandboxed tasks.
              ''
          ++ lib.optional (!loopback && !lib.hasPrefix "https://" (toString cfg.url)) ''
            services.joseph listens on ${cfg.listenAddress}, which is not a loopback
            address, and `url` is not an https:// address. The web app speaks plain
            HTTP, so logins and session cookies cross the network unencrypted, and
            browsers refuse notifications, the microphone and the installed app
            outside a secure context. Put a proxy that handles HTTPS in front
            (services.joseph.nginx.enable) and set `url` to its https:// address.
          ''
          ++ lib.optional (cfg.nginx.enable && !vhostTls) ''
            services.joseph.nginx.enable is on, but nginx does not listen for HTTPS
            on services.nginx.virtualHosts."${cfg.host}": set forceSSL with enableACME
            or useACMEHost, or onlySSL with sslCertificate and sslCertificateKey.
            enableACME alone gets a certificate and does not use it, and
            services.nginx.defaultListen lines that all say ssl = false leave the
            virtual host with plain HTTP only.
          ''
          ++ lib.optional (cfg.nginx.enable && !nginxReadTimeout) ''
            services.joseph.nginx.enable is on, but the extraConfig of
            services.nginx.virtualHosts."${cfg.host}".locations."/" takes the place
            of the module's and sets no proxy_read_timeout. nginx then closes a
            quiet websocket after a minute, and a terminal left idle drops. Add
            "proxy_read_timeout 1h;" and "proxy_send_timeout 1h;" to it.
          ''
          ++ lib.optional (cfg.nginx.enable && loggedPaths != [ ]) ''
            services.joseph.nginx.enable is on, but this host's own extraConfig for
            ${lib.concatStringsSep " and " loggedPaths} on
            services.nginx.virtualHosts."${cfg.host}" takes the place of the
            module's, and nginx logs the addresses asked for there again. They
            hold login tokens, or the folders and tokens of the editor. Add
            "access_log off;" and "error_log /dev/null;" to it.
          ''
          ++ lib.optional (cfg.nginx.enable && !lib.hasPrefix "https://" (toString cfg.url)) ''
            services.joseph.nginx.enable is on, but services.joseph.url is not an
            https:// address. Set it to the address browsers use, such as
            "https://${cfg.host}", or login links and the session cookie will be
            made for plain HTTP.
          '';

        assertions = [
          {
            # The script hosts added before the module copied the variables
            # itself. Beside the module's it still runs, after the start,
            # and copies whatever it was written to copy, private names
            # included, so it has to go in the same switch.
            assertion =
              !lib.any (command: lib.hasInfix "tmux" (toString command)) (
                lib.toList (config.systemd.services.joseph.serviceConfig.ExecStartPost or [ ])
              );
            message = ''
              systemd.services.joseph.serviceConfig.ExecStartPost runs something
              that names tmux, such as a script of the host's that copies
              services.joseph.environment into tmux. services.joseph copies the
              variables agents get into tmux itself, at each start, and leaves
              out the private ones; such a script can put them back. Remove it.
            '';
          }
          {
            assertion = !cfg.nginx.enable || cfg.host != "localhost";
            message = ''
              services.joseph.nginx.enable needs services.joseph.host to be the
              host name browsers use to reach the server, not "localhost".
            '';
          }
        ];
      }

      (mkIf cfg.nginx.enable {
        services.nginx = {
          enable = true;
          recommendedProxySettings = lib.mkDefault true;
          recommendedTlsSettings = lib.mkDefault true;
          virtualHosts.${cfg.host} = {
            # Defaults, so that a host can keep a location of its own.
            locations."/" = {
              proxyPass = lib.mkDefault "http://${upstreamHost}:${toString cfg.port}";
              proxyWebsockets = lib.mkDefault true;
              # Pages, the terminal and dictation stay connected over
              # websockets, for as long as a page is open. The timeouts are
              # this location's alone, so that the host's other locations
              # on the virtual host keep their own. A host's extraConfig
              # here takes the place of these lines, since nginx refuses
              # the same setting twice in one block, and the module warns
              # when it leaves the read timeout out.
              extraConfig = lib.mkDefault ''
                proxy_read_timeout 1h;
                proxy_send_timeout 1h;
              '';
            };
            # A login link has its token in the address, and nginx writes the
            # address of each request to its access log, and to its error log
            # when the server does not answer. This is the location above, a
            # host's changes to it included, with both logs off. `access_log
            # off` puts out any other access log beside it, but nginx writes
            # to every error log a location names, so a host's is left out.
            locations."/login/link/" = unloggedLocation "/login/link/";
            # The editor's addresses name folders and hold the tokens its
            # connections come back with, so they are not logged either.
            locations."/vscode/" = mkIf cfg.editor.enable (unloggedLocation "/vscode/");
          };
        };
      })

      (mkIf (cfg.subscriptions.topics != [ ] || cfg.subscriptions.mqtt.url != null) {
        assertions = [
          {
            assertion =
              cfg.subscriptions.mqtt.passwordFile == null
              || !(lib.hasPrefix builtins.storeDir cfg.subscriptions.mqtt.passwordFile);
            message = ''
              services.joseph.subscriptions.mqtt.passwordFile is in the Nix store, where every
              user can read it. Give the path of a file outside the store, as a string.
            '';
          }
          {
            # The URL goes into the service's environment and the unit file, which
            # every user can read, so it must not carry a login. The message does
            # not repeat it.
            assertion = cfg.subscriptions.mqtt.url == null || !(lib.hasInfix "@" cfg.subscriptions.mqtt.url);
            message = ''
              services.joseph.subscriptions.mqtt.url has a user or password in it ("user:password@").
              Give the user as mqtt.username and the password as mqtt.passwordFile.
            '';
          }
          {
            assertion = cfg.subscriptions.mqtt.passwordFile == null || cfg.subscriptions.mqtt.username != null;
            message = ''
              services.joseph.subscriptions.mqtt.passwordFile is set without mqtt.username.
              The broker is sent the password only with a user name.
            '';
          }
          {
            # The topics are joined with commas into one variable.
            assertion = lib.all (
              t: t != "" && builtins.match ".*[, \t\n].*" t == null
            ) cfg.subscriptions.topics;
            message = ''
              services.joseph.subscriptions.topics has an empty filter, or one with a comma or
              a space in it. Give each filter as one item of the list.
            '';
          }
        ];

        systemd.services.joseph = {
          environment = {
            JOSEPH_SUBSCRIPTION_MAX_RATE = toString cfg.subscriptions.maxRate;
            JOSEPH_SUBSCRIPTION_TOTAL_RATE = toString cfg.subscriptions.totalRate;
          }
          // lib.optionalAttrs (cfg.subscriptions.topics != [ ]) {
            JOSEPH_SUBSCRIPTION_TOPICS = lib.concatStringsSep "," cfg.subscriptions.topics;
          }
          // lib.optionalAttrs (cfg.subscriptions.mqtt.url != null) {
            JOSEPH_MQTT_URL = cfg.subscriptions.mqtt.url;
            JOSEPH_MQTT_CLIENT_ID = cfg.subscriptions.mqtt.clientId;
          }
          // lib.optionalAttrs (cfg.subscriptions.mqtt.username != null) {
            JOSEPH_MQTT_USERNAME = cfg.subscriptions.mqtt.username;
          };

          serviceConfig.LoadCredential = lib.optional (
            cfg.subscriptions.mqtt.passwordFile != null
          ) "mqtt-password:${cfg.subscriptions.mqtt.passwordFile}";
        };
      })

      (mkIf cfg.editor.enable {
        # The editor's unit is to hold no variables but the PATH NixOS
        # makes for it, since its first command runs as root. The module
        # keeps to that; this says so when a host's configuration does not.
        warnings =
          let
            unit = config.systemd.services.joseph-editor;
            given =
              lib.subtractLists [ "PATH" ] (lib.attrNames unit.environment)
              ++ lib.optional (
                lib.filter (entry: entry != "") (lib.toList (unit.serviceConfig.Environment or [ ])) != [ ]
              ) "Environment in its serviceConfig"
              ++ lib.optional (unit.serviceConfig ? EnvironmentFile) "an EnvironmentFile"
              ++ lib.optional (unit.serviceConfig ? PassEnvironment) "PassEnvironment";
            # What systemd gives every unit, of which a program's loader
            # reads these before the program starts.
            loader = lib.filter (name: builtins.match "LD_.*|GLIBC_TUNABLES" name != null) (
              lib.attrNames config.systemd.globalEnvironment
            );
          in
          lib.optional (given != [ ]) ''
            systemd.services.joseph-editor is given variables by this host's
            configuration (${lib.concatStringsSep ", " given}). systemd hands a
            unit's variables to each of its commands, and the first command of
            this unit runs as root. Put variables for the editor's terminal in
            services.joseph.environment, which the editor's own start script
            sets as the server's user.
          ''
          ++ lib.optional (loader != [ ]) ''
            systemd.globalEnvironment sets ${lib.concatStringsSep ", " loader} for
            every unit, and the first command of joseph-editor.service runs as
            root. The loader reads such a variable before that command starts,
            so the command cannot clear it. Set it on the units that need it
            instead.
          ''
          ++ lib.optional (editorSpecifiers != [ ]) ''
            services.joseph.environment sets ${lib.concatStringsSep ", " editorSpecifiers}
            with a systemd specifier (a "%" and a letter). systemd fills it in
            for the server, but the editor is given its variables by its start
            script, so its terminal gets the value as it is written. Write the
            value out, such as /run for %t, so that both get the same.
          '';

        systemd.services.joseph.environment = {
          JOSEPH_EDITOR_SOCKET = editorSocket;
          JOSEPH_EDITOR_RESTART_FILE = editorRestartFile;
          JOSEPH_EDITOR_RUN_FILE = editorRunFile;
          JOSEPH_EDITOR_HOLD_FILE = editorHoldFile;
          JOSEPH_EDITOR_PREFERENCES_DIR = "${cfg.editor.dataDir}/preferences";
        };

        # openvscode-server for the web app to serve under /vscode
        # (Joseph.Editor). It has no login of its own, hence
        # --without-connection-token: the socket is in a folder only the
        # server's user can enter, and the web app passes on only what a
        # logged-in device asks for. There is no TCP port.
        systemd.services.joseph-editor = {
          description = "Joseph: the editor (openvscode-server)";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];

          path = [
            pkgs.git
            pkgs.coreutils
            pkgs.bashInteractive
          ]
          ++ harnessPackages
          ++ cfg.extraPackages;

          # The editor's terminal gets what a task's shell gets: the
          # operator's variables, less the server's own. They are given
          # here, by the script that runs as the server's user, and not in
          # the unit's `environment`: systemd hands that to every command
          # of the unit, the one that runs as root included, and that one
          # is to be given nothing of the operator's, cleared or not. `env`
          # sets them for the editor alone, so the shell that runs this
          # script is not changed by them either.
          script = ''
            # The profiles are those of the home and the user the editor
            # is given, where `environment` names others than the unit's.
            home=${lib.escapeShellArg (editorVariables.HOME or "")}
            user=${lib.escapeShellArg (editorVariables.USER or "")}
            export PATH="$PATH:''${home:-$HOME}/.nix-profile/bin:/etc/profiles/per-user/''${user:-$USER}/bin:/run/wrappers/bin:/run/current-system/sw/bin"
            # The editor does not start over a socket a killed one left behind.
            rm -f ${lib.escapeShellArg editorSocket}
            exec ${pkgs.coreutils}/bin/env ${
              lib.escapeShellArgs (lib.mapAttrsToList (name: value: "${name}=${value}") editorVariables)
            } ${cfg.editor.package}/bin/openvscode-server ${
              lib.escapeShellArgs (
                [
                  "--socket-path"
                  editorSocket
                  # The path the web app serves it under (Joseph.Editor.base_path/0).
                  "--server-base-path"
                  "/vscode"
                  "--without-connection-token"
                  "--telemetry-level"
                  "off"
                  "--accept-server-license-terms"
                  "--server-data-dir"
                  cfg.editor.dataDir
                  "--reconnection-grace-time"
                  (toString cfg.editor.reconnectionGraceTime)
                ]
                ++ cfg.editor.extraArgs
              )
            }
          '';

          serviceConfig = {
            User = cfg.user;
            Group = cfg.group;
            # As root ("+"), before each start: this run's ID, where the
            # server reads it and its user cannot write it. The unit has
            # none of the operator's variables for it to be given.
            ExecStartPre = [ "+${pkgs.coreutils}/bin/env -i ${editorRunScript} \${INVOCATION_ID}" ];
            # The socket's folder, for the server's user alone. It goes
            # when the service stops, and the socket with it.
            RuntimeDirectory = "joseph-editor";
            RuntimeDirectoryMode = "0700";
            # The socket itself, and what the editor writes, likewise.
            UMask = "0077";
            Restart = "always";
            RestartSec = 1;
            # A restart ends everything the editor started, its terminals
            # and whatever runs in them: systemd stops the whole control
            # group. A shell ignores the first signal, so it is also hung
            # up on, and what is left after five seconds is killed. The
            # web app keeps the editor shut until this is done.
            KillMode = "control-group";
            SendSIGHUP = true;
            TimeoutStopSec = 5;
          }
          // lib.optionalAttrs (cfg.editor.dataDir == "/var/lib/joseph/editor") {
            StateDirectory = "joseph/editor";
            StateDirectoryMode = "0700";
            WorkingDirectory = "%S/joseph/editor";
          };
        };

        # The editor keeps a terminal running after the browser that
        # opened it has gone, and cannot say which browser opened which.
        # So when a device is logged out the server writes this file, and
        # systemd restarts the editor (Joseph.Editor.Guard). The server
        # lets nobody into the editor from the logout until it sees
        # another run of the unit in the run file, and asks again every
        # ten seconds while it does not.
        systemd.paths.joseph-editor-restart = {
          description = "Joseph: restart the editor when a device is logged out";
          wantedBy = [ "multi-user.target" ];
          pathConfig.PathModified = editorRestartFile;
        };

        systemd.services.joseph-editor-restart = {
          description = "Joseph: restart the editor";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.systemd}/bin/systemctl try-restart joseph-editor.service";
          };
        };
      })

      (mkIf speech.enable {
        assertions = [
          {
            assertion = speech.voices ? ${speech.voice};
            message = "services.joseph.speech.voice is ${speech.voice}, which is not one of services.joseph.speech.voices.";
          }
          {
            assertion = lib.all (name: builtins.match "[A-Za-z0-9_-]+" name != null) (
              lib.attrNames speech.voices
            );
            message = "The names in services.joseph.speech.voices may hold letters, digits, _ and - only.";
          }
        ];

        # The recordings are OpenSLR's SLR83, CC BY-SA 4.0 (NOTICE).
        services.joseph.speech.voices.northern_english_male =
          let
            file =
              ending: hash:
              pkgs.fetchurl {
                name = "en_GB-northern_english_male-medium${ending}";
                url = "https://huggingface.co/rhasspy/piper-voices/resolve/6f75de497640247e030d7607ac2a5fe335b6f8e9/en/en_GB/northern_english_male/medium/en_GB-northern_english_male-medium${ending}";
                inherit hash;
              };
          in
          {
            model = lib.mkDefault (file ".onnx" "sha256-QRmdVXdsFCwVHgGM93vqgMpfAbe4NPgc14HfW3Ub8vs=");
            config = lib.mkDefault (file ".onnx.json" "sha256-AVnUgWCSOOR+MRFEltAEuG17SdH5WoGt+25f91jZkBM=");
          };

        # Reading aloud: Piper on the CPU. It needs no GPU, no network
        # beyond the loopback and no files but its voices, and it logs
        # nothing of what it is sent.
        systemd.services.joseph-speech = {
          description = "Joseph: speech for reading aloud (Piper)";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig = engine "joseph-speech" // {
            SupplementaryGroups = [ ];
            PrivateDevices = true;
            DeviceAllow = [ ];
            # It compiles nothing, so it has nothing to keep.
            CacheDirectory = [ ];
            Environment = [ ];
            PrivateUsers = true;
            # Not `ProcSubset = "pid"` with it: that hides /proc/cpuinfo, and
            # the engine then does not know what the CPU can do.
            ProtectProc = "invisible";
            UMask = "0077";
            RestrictAddressFamilies = [ "AF_INET" ];
            MemoryDenyWriteExecute = true;
            # What is left out answers with an error, so that a library that
            # tries it goes on without.
            SystemCallFilter = [
              "@system-service"
              "~@privileged @resources"
            ];
            SystemCallErrorNumber = "EPERM";
            ExecStart = utils.escapeSystemdExecArgs (
              [
                "${speechPython}/bin/python3"
                "-I"
                "${./speech/joseph_speech.py}"
                "--port"
                (toString speech.port)
                "--threads"
                (toString speech.threads)
              ]
              ++ lib.concatLists (
                lib.mapAttrsToList (name: voice: [
                  "--voice"
                  "${name}=${voiceFile name voice}"
                ]) speech.voices
              )
            );
            ExecStartPost = utils.escapeSystemdExecArgs [
              "${pkgs.curl}/bin/curl"
              "-sf"
              "-o"
              "/dev/null"
              "--retry"
              "60"
              "--retry-connrefused"
              "--retry-delay"
              "1"
              "${speechUrl}/health"
            ];
            TimeoutStartSec = 120;
            # With the default voice, ordinary replies take 250 MB, and the
            # worst text found takes about 590 MB. What limits it is the length
            # of the parts the service makes sentences in (SOUNDS_AT_ONCE).
            MemoryMax = "${toString (512 + 512 * lib.length (lib.attrNames speech.voices))}M";
            SystemCallArchitectures = "native";
            CapabilityBoundingSet = "";
          };
        };

        # The server finds the voices here.
        systemd.services.joseph.environment = {
          JOSEPH_SPEECH_URL = speechUrl;
          JOSEPH_SPEECH_VOICES = lib.concatStringsSep "," (lib.attrNames speech.voices);
          JOSEPH_SPEECH_VOICE = speech.voice;
        };
      })

      (mkIf dictation.enable {
        warnings = lib.optional (dictation.correction.local.rocm && !dictation.gpu) ''
          services.joseph.dictation.correction.local.rocm is set but
          services.joseph.dictation.gpu is false, so the local model runs on
          the CPU and rocm has no effect. Set gpu = true to use ROCm.
        '';

        assertions = [
          {
            assertion = !(dictation.quick.enable && dictation.quick.answers == "anthropic") || dictation.quick.keyFile != null;
            message = ''
              services.joseph.dictation.quick.answers is "anthropic", which
              needs services.joseph.dictation.quick.keyFile, a file holding
              an Anthropic API key.
            '';
          }
          {
            assertion =
              let
                place = dictation.quick.place;
                set = builtins.filter (value: value != null) [
                  place.name
                  place.latitude
                  place.longitude
                ];
              in
              builtins.length set == 0 || builtins.length set == 3;
            message = ''
              services.joseph.dictation.quick.place needs its name, latitude
              and longitude together, or none of them.
            '';
          }
        ];

        # Mesa's Vulkan drivers in /run/opengl-driver, where the Vulkan loader
        # looks for them.
        hardware.graphics.enable = mkIf dictation.gpu (lib.mkDefault true);

        systemd.services.joseph-whisper = {
          description = "Joseph dictation: whisper.cpp server";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig =
            engine "joseph-whisper"
            //
              whisperServer dictation.whisper.package dictation.whisper.model dictation.whisper.port
                dictation.whisper.extraArgs
            // {
              MemoryMax = "3G";
            };
        };

        # Live text while the user speaks: a small model, about once a second.
        # It is a server of its own because whisper-server finishes a pass it
        # has started even when the caller has gone, so a live pass on the
        # final pass's server would hold up the final text.
        systemd.services.joseph-whisper-interim = mkIf interim {
          description = "Joseph dictation: whisper.cpp server for live text";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig =
            engine "joseph-whisper-interim"
            //
              whisperServer dictation.whisper.package dictation.interim.model dictation.interim.port
                dictation.interim.extraArgs
            // {
              MemoryMax = "1G";
              # Behind the final pass's server when both want the CPU.
              Nice = 10;
            };
        };

        # The end of speech: a turn model on the CPU. It needs no GPU, no
        # network beyond the loopback and no files but its own model, and
        # it logs nothing of what it is sent.
        systemd.services.joseph-voice = mkIf turn {
          description = "Joseph dictation: turn model (end of speech)";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig = engine "joseph-voice" // {
            SupplementaryGroups = [ ];
            PrivateDevices = true;
            DeviceAllow = [ ];
            ExecStart = utils.escapeSystemdExecArgs [
              "${voicePython}/bin/python3"
              "-I"
              "${./voice/joseph_voice.py}"
              "--model"
              dictation.turn.model
              "--port"
              (toString dictation.turn.port)
              "--threads"
              (toString dictation.turn.threads)
            ];
            ExecStartPost = utils.escapeSystemdExecArgs [
              "${pkgs.curl}/bin/curl"
              "-sf"
              "-o"
              "/dev/null"
              "--retry"
              "30"
              "--retry-connrefused"
              "--retry-delay"
              "1"
              "http://127.0.0.1:${toString dictation.turn.port}/health"
            ];
            TimeoutStartSec = 60;
            MemoryMax = "512M";
            SystemCallArchitectures = "native";
            CapabilityBoundingSet = "";
          };
        };

        systemd.services.joseph-llm = mkIf localModel {
          description = "Joseph dictation: local correction model (llama.cpp)";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig =
            engine "joseph-llm"
            // lib.optionalAttrs (dictation.gpu && dictation.correction.local.rocm) {
              # ROCm's compute device, beside the render node.
              DeviceAllow = [
                "char-drm rw"
                "char-kfd rw"
              ];
            }
            // {
              ExecStart = utils.escapeSystemdExecArgs (
                [
                  "${dictation.correction.local.package}/bin/llama-server"
                  "--model"
                  dictation.correction.local.model
                  "--host"
                  "127.0.0.1"
                  "--port"
                  (toString dictation.correction.local.port)
                  "--n-gpu-layers"
                  (if dictation.gpu then "99" else "0")
                  "--ctx-size"
                  "4096"
                  "--parallel"
                  "1"
                  "--threads"
                  (toString dictation.threads)
                  "--reasoning"
                  "off"
                  "--no-webui"
                  # /slots would show a dictation's prompt to any local process.
                  "--no-slots"
                  # Qwen3.5-4B on Vulkan (Radeon 680M) turned to NaN output after 15
                  # to 45 requests and stayed so until a restart. With the prompt
                  # cache and its checkpoints off it lasted about 140 requests
                  # before it did. Each request then reads its whole prompt again,
                  # about 0.15 s more.
                  "--cache-ram"
                  "0"
                  "--ctx-checkpoints"
                  "0"
                  "--no-cache-prompt"
                  "--sleep-idle-seconds"
                  (toString dictation.correction.local.idleUnloadSeconds)
                ]
                ++ dictation.correction.local.extraArgs
              );
              # Compiles the shaders and fills the prompt cache before the first
              # dictation needs them.
              ExecStartPost = utils.escapeSystemdExecArgs [
                "${pkgs.curl}/bin/curl"
                "-sf"
                "-o"
                "/dev/null"
                "--retry"
                "60"
                "--retry-connrefused"
                "--retry-delay"
                "1"
                "-H"
                "Content-Type: application/json"
                "-d"
                ''{"messages":[{"role":"user","content":"ok"}],"max_tokens":1}''
                "http://127.0.0.1:${toString dictation.correction.local.port}/v1/chat/completions"
              ];
              TimeoutStartSec = 300;
              MemoryMax = "6G";
            };
        };

        # The server finds the engines here.
        systemd.services.joseph.environment = {
          JOSEPH_WHISPER_URL = "http://127.0.0.1:${toString dictation.whisper.port}";
          JOSEPH_DICTATION_CORRECTION = dictation.correction.backend;
          JOSEPH_DICTATION_CLAUDE = lib.boolToString dictation.correction.claude;
          JOSEPH_DICTATION_MAX_SECONDS = toString dictation.maxSeconds;
          JOSEPH_WHISPER_RESTART_FILE = "/run/joseph/whisper-restart";
        }
        // lib.optionalAttrs interim {
          JOSEPH_WHISPER_INTERIM_URL = "http://127.0.0.1:${toString dictation.interim.port}";
          JOSEPH_DICTATION_INTERIM_EVERY = toString dictation.interim.every;
        }
        // lib.optionalAttrs turn {
          JOSEPH_VOICE_URL = "http://127.0.0.1:${toString dictation.turn.port}";
          JOSEPH_DICTATION_TURN = dictation.turn.mode;
        }
        // lib.optionalAttrs dictation.quick.enable (
          {
            JOSEPH_QUICK = "1";
            JOSEPH_QUICK_ANSWERS = dictation.quick.answers;
            JOSEPH_QUICK_MODEL = dictation.quick.model;
          }
          // lib.optionalAttrs (dictation.quick.keyFile != null) {
            # A string, so that the file is not copied into the store.
            JOSEPH_QUICK_KEY_FILE = toString dictation.quick.keyFile;
          }
          // lib.optionalAttrs (dictation.quick.place.name != null) {
            JOSEPH_QUICK_PLACE = dictation.quick.place.name;
          }
          // lib.optionalAttrs (dictation.quick.place.latitude != null) {
            JOSEPH_QUICK_LATITUDE = toString dictation.quick.place.latitude;
          }
          // lib.optionalAttrs (dictation.quick.place.longitude != null) {
            JOSEPH_QUICK_LONGITUDE = toString dictation.quick.place.longitude;
          }
        )
        // lib.optionalAttrs localModel {
          JOSEPH_LLM_URL = "http://127.0.0.1:${toString dictation.correction.local.port}";
          JOSEPH_LLM_RESTART_FILE = "/run/joseph/llm-restart";
        };

        # On the Radeon 680M a model can turn to NaN output and stay so until
        # it restarts. The server writes this file when it sees that (at most
        # once in two minutes), and systemd restarts joseph-llm.
        systemd.paths.joseph-llm-restart = mkIf localModel {
          description = "Joseph dictation: restart the local model when asked";
          wantedBy = [ "multi-user.target" ];
          pathConfig.PathModified = "/run/joseph/llm-restart";
        };

        systemd.services.joseph-llm-restart = mkIf localModel {
          description = "Joseph dictation: restart the local model";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.systemd}/bin/systemctl try-restart joseph-llm.service";
          };
        };

        # The same for Whisper, when what it gives looks like a broken GPU's
        # output (see Joseph.Dictation.Whisper.garbled/2).
        systemd.paths.joseph-whisper-restart = {
          description = "Joseph dictation: restart whisper-server when asked";
          wantedBy = [ "multi-user.target" ];
          pathConfig.PathModified = "/run/joseph/whisper-restart";
        };

        systemd.services.joseph-whisper-restart = {
          description = "Joseph dictation: restart whisper-server";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.systemd}/bin/systemctl try-restart joseph-whisper.service";
          };
        };
      })
    ]
  );
}
