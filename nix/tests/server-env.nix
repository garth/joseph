# Check of what the server's unit and the editor are given. The units are
# evaluated: the server is told the names that are its alone, and the
# editor's unit, whose first step runs as root, holds none of the
# operator's variables. The editor's start script is run with a stand-in
# for the editor, which gets the operator's variables less the server's
# own. The server's start script and the script that updates the tmux
# server are also run, with a stand-in for the release, since what they do
# depends on
# an environment that a systemd `EnvironmentFile` can change after Nix has
# finished. The start script updates the tmux server before it starts the
# release, so the stand-in also writes down what tmux holds by then. Run
# with `nix build .#checks.<system>.server-env`.
{ nixpkgs, pkgs }:
let
  inherit (nixpkgs) lib;

  # What the start script hands to the release, and what tmux holds for
  # agents when the release starts.
  release = pkgs.writeShellScriptBin "joseph" ''
    printf '%s' "$RELEASE_COOKIE" > "$SEEN"
    printf '%s' "''${JOSEPH_SERVER_ONLY_ENV-}" > "$SEEN.only"
    ${lib.getExe pkgs.tmux} -L joseph show-environment -g > "$SEEN.tmux" 2>/dev/null || true
  '';

  # A stand-in for the editor, which writes down what it was given.
  editorPackage = pkgs.writeShellScriptBin "openvscode-server" ''
    ${pkgs.coreutils}/bin/env > "$EDITOR_SEEN"
  '';

  evaluateWith =
    extra: joseph:
    (lib.nixosSystem {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        ../module.nix
        {
          services.joseph = {
            enable = true;
            package = release;
            editor.enable = true;
            editor.package = editorPackage;
            paths = lib.genAttrs [ "scratch" "workspaces" "files" "uploads" "vault" ] (
              name: "/tmp/joseph-check/${name}"
            );
          };
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "none";
            fsType = "tmpfs";
          };
          system.stateVersion = "25.05";
        }
        {
          services.joseph = {
            paths.database = "/tmp/joseph-check/joseph.db";
          }
          // joseph;
        }
        extra
      ];
    }).config.systemd.services;

  evaluate = evaluateWith { };

  # A tmux that writes down the environment and the command line it was
  # run with, each run after a line `--`, to the files the check opens as
  # descriptors 8 and 9. They need no variable, since a run of tmux may be
  # given none.
  watchedTmux = pkgs.writeShellScriptBin "tmux" ''
    if { : >&8; } 2>/dev/null; then
      { echo --; ${pkgs.coreutils}/bin/env; } >&8
      { echo --; printf '%s\n' "$@"; } >&9
    fi
    # A file `refuse-<command>` makes it refuse that tmux command.
    if [ -e "''${HOME-}/refuse-''${3-}" ]; then exit 1; fi
    exec ${lib.getExe pkgs.tmux} "$@"
  '';

  # Every name Joseph.ServerEnv keeps from agents, read from its source,
  # and one for each prefix.
  serverNames =
    lib.concatMap
      (
        part:
        lib.filter (word: word != "") (
          lib.splitString " " (lib.replaceStrings [ "\n" ] [ " " ] (lib.elemAt part 1))
        )
      )
      (
        lib.filter lib.isList (
          builtins.split "@(secrets|settings|runtime|unit) ~w[(]([^)]*)[)]" (
            builtins.readFile ../../lib/joseph/server_env.ex
          )
        )
      )
    ++ [
      "JOSEPH_MADE_UP"
      "PHX_MADE_UP"
      "RELEASE_MADE_UP"
    ];

  # Every name of the server's own (test/joseph/server_env_test.exs checks
  # that the module's list is Joseph.ServerEnv's), some of the prefixed
  # ones, and those the operator adds in both of the ways there are.
  own = {
    JOSEPH_DEFAULT_TIME_ZONE = "Europe/London";
    JOSEPH_SERVER_ONLY_ENV = "NAMED_IN_THE_VARIABLE, ALSO_THERE";
    PHX_MADE_UP = "1";
    RELEASE_MADE_UP = "1";
    SECRET_KEY_BASE = "made-up";
    PORT = "4999";
    BINDIR = "/made/up";
    ROOTDIR = "/made/up";
    CREDENTIALS_DIRECTORY = "/made/up";
    NOTIFY_SOCKET = "/made/up";
    SERVICE_API_TOKEN = "made-up";
    NAMED_IN_THE_VARIABLE = "made-up";
    ALSO_THERE = "made-up";
  };

  # What the operator gives agents and the editor's terminal. A value
  # arrives as it is, whatever is in it.
  others = {
    DOCKER_HOST = "unix:///made/up.sock";
    ODD_VALUE = ''it's "odd" $HOME `pwd` ; } # \n'';
  };

  system = evaluate {
    environment = own // others;
    serverOnlyEnvironment = [ "SERVICE_API_TOKEN" ];
  };

  editorUnit = system.joseph-editor;
  server = system.joseph.environment;

  # Git exits with an error when a numbered setting is missing.
  gitSystem = evaluate {
    environment = {
      GIT_CONFIG_COUNT = "3";
      GIT_CONFIG_KEY_0 = "user.name";
      GIT_CONFIG_VALUE_0 = "Server";
      GIT_CONFIG_KEY_1 = "http.extraHeader";
      GIT_CONFIG_VALUE_1 = "Authorization: made-up";
      GIT_CONFIG_KEY_2 = "user.email";
      GIT_CONFIG_VALUE_2 = "server@example.org";
    };
    serverOnlyEnvironment = [ "GIT_CONFIG_VALUE_1" ];
  };

  # A host that gives the editor's terminal a home and a user other than
  # the unit's.
  homeSystem = evaluate {
    environment = {
      HOME = "/made/up/home";
      USER = "made-up-user";
    };
  };

  watched = evaluateWith { nixpkgs.overlays = [ (_final: _prev: { tmux = watchedTmux; }) ]; } {
    environment.FOR_THE_SERVER = "made-up";
    serverOnlyEnvironment = [ "FOR_THE_SERVER" ];
  };

  # The `joseph` command in front of a stand-in for the release's script,
  # which writes down how it was run.
  cli = pkgs.runCommand "joseph-cli" { } ''
    mkdir -p $out/bin
    cat > $out/bin/joseph-release <<'EOF'
    #!${pkgs.runtimeShell}
    printf '%s\n' "$@" > "$HOME/cli-args"
    env > "$HOME/cli-env"
    EOF
    chmod +x $out/bin/joseph-release
    substitute ${../cli.sh} $out/bin/joseph \
      --subst-var-by shell ${pkgs.runtimeShell} \
      --subst-var-by coreutils ${pkgs.coreutils} \
      --subst-var-by release $out/bin/joseph-release
    chmod +x $out/bin/joseph
  '';

  # The auto-compact window made the server's alone by the option.
  windowOwn = evaluate {
    serverOnlyEnvironment = [ "CLAUDE_CODE_AUTO_COMPACT_WINDOW" ];
  };

  # The variables a unit hands to each of its commands.
  unitNames =
    unit:
    lib.attrNames unit.environment
    ++ lib.optional (unit.serviceConfig ? EnvironmentFile) "an EnvironmentFile"
    ++ lib.optional (unit.serviceConfig ? PassEnvironment) "PassEnvironment";

  failures = lib.filter (c: !c.ok) [
    {
      # systemd reads an EnvironmentFile afresh for each process it starts,
      # so a script of its own could be told other values and other
      # private names than the server is.
      name = "tmux is updated by the start script, not after it";
      ok = !(system.joseph.serviceConfig ? ExecStartPost);
    }
    {
      # systemd hands a unit's environment to every command of the unit,
      # and the editor's first one runs as root. So the unit has the PATH
      # NixOS makes and nothing else, and the editor's variables are given
      # by its start script, which is run further down.
      name = "the editor's unit holds none of the operator's variables";
      ok = unitNames editorUnit == [ "PATH" ] && unitNames gitSystem.joseph-editor == [ "PATH" ];
    }
    {
      name = "the editor's first step is the only one that runs as root";
      ok =
        lib.length (lib.toList editorUnit.serviceConfig.ExecStartPre) == 1
        && lib.all (
          key:
          lib.all (command: !(lib.hasPrefix "+" command) && !(lib.hasPrefix "!" command)) (
            lib.toList (editorUnit.serviceConfig.${key} or [ ])
          )
        ) [ "ExecStart" "ExecStartPost" "ExecStop" "ExecStopPost" "ExecReload" "ExecCondition" ];
    }
    {
      name = "the server is told which names are its alone";
      ok =
        (server.JOSEPH_SERVER_ONLY_ENV or null) == "SERVICE_API_TOKEN,NAMED_IN_THE_VARIABLE,ALSO_THERE";
    }
    {
      name = "the server still gets them";
      ok = (server.SERVICE_API_TOKEN or null) == "made-up";
    }
  ];
in
pkgs.runCommand "joseph-server-env-check" { nativeBuildInputs = [ pkgs.tmux ]; } (
  if failures != [ ] then
    "echo ${lib.escapeShellArg (lib.concatMapStringsSep ", " (c: c.name) failures)} >&2; exit 1"
  else
    ''
      fail() { echo "$1" >&2; exit 1; }

      # Every variable the pinned systemd gives a service's processes
      # (systemd.exec(5), "Environment Variables in Spawned Processes") is
      # the server's own or one agents are meant to have, so a name that
      # a newer systemd adds is not missed.
      zcat -f ${pkgs.systemd.man}/share/man/man5/systemd.exec.5* |
        sed -n '/^\.SH "ENVIRONMENT VARIABLES IN SPAWNED PROCESSES"/,/^\.SH /p' |
        grep -A1 '^\.PP' | grep '^\\fI\$' | grep -o '\$[A-Z_]*' | tr -d '$' | sort -u > "$TMPDIR/systemd-names"
      [ "$(wc -l < "$TMPDIR/systemd-names")" -ge 40 ] || fail "systemd.exec(5) names $(wc -l < "$TMPDIR/systemd-names") variables"
      for name in ${lib.escapeShellArgs serverNames} \
        PATH LANG USER LOGNAME HOME SHELL XDG_RUNTIME_DIR TMPDIR TERM REMOTE_ADDR REMOTE_PORT SO_COOKIE; do
        echo "$name"
      done | sort -u > "$TMPDIR/known-names"
      unknown=$(comm -23 "$TMPDIR/systemd-names" "$TMPDIR/known-names")
      [ -z "$unknown" ] || fail "systemd gives the server variables that are not in Joseph.ServerEnv: $(echo $unknown)"

      # The editor's start script gives the editor the operator's
      # variables as they are, less the server's own. It is run with
      # nothing else to hand on but what finds its way home.
      editor() { env -i HOME="$TMPDIR" USER=joseph PATH="$PATH" EDITOR_SEEN="$TMPDIR/editor" "$1"; }
      editor ${editorUnit.serviceConfig.ExecStart}
      ${lib.concatMapStrings (name: ''
        grep -qxF -- ${lib.escapeShellArg "${name}=${others.${name}}"} "$TMPDIR/editor" || fail "the editor was not given ${name} as it is"
      '') (lib.attrNames others)}
      for name in ${lib.escapeShellArgs (lib.attrNames own)}; do
        ! grep -q "^$name=" "$TMPDIR/editor" || fail "the editor was given $name, which is the server's own"
      done
      # Git exits with an error when a numbered setting is missing, so with
      # one of them private the editor gets the others, numbered afresh.
      editor ${gitSystem.joseph-editor.serviceConfig.ExecStart}
      [ "$(grep '^GIT_CONFIG_' "$TMPDIR/editor" | sort)" = "$(printf '%s\n' GIT_CONFIG_COUNT=2 \
        GIT_CONFIG_KEY_0=user.name GIT_CONFIG_KEY_1=user.email \
        GIT_CONFIG_VALUE_0=Server GIT_CONFIG_VALUE_1=server@example.org)" ] ||
        fail "the editor's git settings: $(grep '^GIT_CONFIG_' "$TMPDIR/editor" | sort | tr '\n' ' ')"

      # The terminal's PATH has the profiles of the home and the user the
      # editor is given: the unit's, or the ones the operator names.
      onPath() { grep '^PATH=' "$TMPDIR/editor" | tr ':' '\n' | grep -qxF -- "$1"; }
      onPath "$TMPDIR/.nix-profile/bin" && onPath /etc/profiles/per-user/joseph/bin ||
        fail "the editor's PATH lacks the profiles of the unit's user: $(grep '^PATH=' "$TMPDIR/editor")"
      editor ${homeSystem.joseph-editor.serviceConfig.ExecStart}
      grep -qxF HOME=/made/up/home "$TMPDIR/editor" || fail "the editor was not given the operator's HOME"
      onPath /made/up/home/.nix-profile/bin && onPath /etc/profiles/per-user/made-up-user/bin ||
        fail "the editor's PATH lacks the profiles of the home and user it is given: $(grep '^PATH=' "$TMPDIR/editor")"
      ! onPath "$TMPDIR/.nix-profile/bin" || fail "the editor's PATH has the profile of a home it is not given"

      export HOME=$TMPDIR USER=joseph STATE_DIRECTORY=$TMPDIR/state RELEASE_TMP=$TMPDIR/release
      export SEEN=$TMPDIR/seen TMUX_TMPDIR=$TMPDIR
      mkdir -p "$STATE_DIRECTORY"

      # The cookie is on the Erlang runtime's command line, so it is only a
      # public word when nothing checks it. The release reads
      # RELEASE_DISTRIBUTION when it starts, and so must this.
      # The unit's own JOSEPH_SERVER_ONLY_ENV comes first, as systemd gives
      # it, and what follows stands for an EnvironmentFile.
      unit=${lib.escapeShellArg "JOSEPH_SERVER_ONLY_ENV=${server.JOSEPH_SERVER_ONLY_ENV}"}
      gitUnit=${lib.escapeShellArg "JOSEPH_SERVER_ONLY_ENV=${gitSystem.joseph.environment.JOSEPH_SERVER_ONLY_ENV}"}
      start() {
        rm -f "$SEEN"
        unset=()
        while [ "$#" -gt 0 ] && [ "''${1#-u}" != "$1" ]; do unset+=("$1"); shift; done
        env "''${unset[@]}" "$unit" "$@" ${system.joseph.serviceConfig.ExecStart}
      }

      start RELEASE_DISTRIBUTION=none
      [ "$(cat "$SEEN")" = none ] || fail "the cookie is a secret with distribution off"

      for on in RELEASE_DISTRIBUTION=sname RELEASE_DISTRIBUTION=name RELEASE_DISTRIBUTION= -uRELEASE_DISTRIBUTION; do
        start "$on"
        [ "$(cat "$SEEN")" != none ] || fail "the cookie is public with $on"
        [ "$(cat "$SEEN")" = "$(cat "$STATE_DIRECTORY/release_cookie")" ] || fail "not the kept cookie with $on"
        [ "$(cat "$SEEN" | wc -c)" -ge 64 ] || fail "a short cookie with $on"
      done

      # Flags for the Erlang runtime can turn distribution on whatever
      # RELEASE_DISTRIBUTION says, and there are several ways to give them.
      # The cookie is then a secret, but not the kept one, which would stay
      # of use to whoever read it from the command line after the server
      # stops: harmless flags are not told from the others.
      fresh() {
        cookie="$(cat "$SEEN")"
        [ "$cookie" != none ] || fail "the cookie is public with $1"
        [ "$cookie" != "$(cat "$STATE_DIRECTORY/release_cookie")" ] || fail "the kept cookie is given with $1"
        [ "$(printf '%s' "$cookie" | wc -c)" -ge 64 ] || fail "a short cookie with $1"
        [ "$cookie" != "''${last-}" ] || fail "the same cookie twice with $1"
        last=$cookie
      }
      for flags in ERL_AFLAGS ERL_FLAGS ERL_ZFLAGS ERL_OTP29_FLAGS ELIXIR_ERL_OPTIONS; do
        start RELEASE_DISTRIBUTION=none "$flags=+S 2"
        fresh "$flags"
        start RELEASE_DISTRIBUTION=none "$flags=-sname joseph"
        fresh "$flags"
      done
      start RELEASE_DISTRIBUTION=none RELEASE_VM_ARGS=/made/up/vm.args
      fresh RELEASE_VM_ARGS

      # With distribution on, flags change nothing.
      start RELEASE_DISTRIBUTION=sname "ERL_AFLAGS=+S 2"
      [ "$(cat "$SEEN")" = "$(cat "$STATE_DIRECTORY/release_cookie")" ] || fail "not the kept cookie with flags and distribution on"

      # An empty one gives no flags, and the others are not flags.
      start RELEASE_DISTRIBUTION=none ERL_AFLAGS= ERL_CRASH_DUMP=/made/up/dump
      [ "$(cat "$SEEN")" = none ] || fail "the cookie is a secret without flags"

      # An EnvironmentFile that sets JOSEPH_SERVER_ONLY_ENV replaces the
      # unit's value, and the names Nix knows are added back to it.
      only() { tr ', ' '\n\n' < "$SEEN.only" | grep -v '^$' | sort -u | tr '\n' ' '; }
      start RELEASE_DISTRIBUTION=none
      [ "$(only)" = "ALSO_THERE NAMED_IN_THE_VARIABLE SERVICE_API_TOKEN " ] || fail "the server's names: $(only)"
      start RELEASE_DISTRIBUTION=none JOSEPH_SERVER_ONLY_ENV=FROM_THE_FILE
      [ "$(only)" = "ALSO_THERE FROM_THE_FILE NAMED_IN_THE_VARIABLE SERVICE_API_TOKEN " ] ||
        fail "the names Nix knows were lost to the file's: $(only)"
      start RELEASE_DISTRIBUTION=none JOSEPH_SERVER_ONLY_ENV=
      [ "$(only)" = "ALSO_THERE NAMED_IN_THE_VARIABLE SERVICE_API_TOKEN " ] || fail "an empty list from the file: $(only)"

      # A name that only the file makes private, while `environment` gives
      # it to the editor, stops the server before it starts.
      refused() {
        rm -f "$SEEN"
        if env "$2" RELEASE_DISTRIBUTION=none "JOSEPH_SERVER_ONLY_ENV=$1" "$3" 2>"$TMPDIR/err"; then
          fail "the server started with $1 private only in the file"
        fi
        [ ! -e "$SEEN" ] || fail "the release ran with $1 private only in the file"
        grep -q "serverOnlyEnvironment" "$TMPDIR/err" || fail "no word of the option with $1"
      }
      refused "OTHER, DOCKER_HOST" "$unit" ${system.joseph.serviceConfig.ExecStart}
      refused GIT_CONFIG_VALUE_0 "$gitUnit" ${gitSystem.joseph.serviceConfig.ExecStart}
      refused GIT_CONFIG_VALUE_2 "$gitUnit" ${gitSystem.joseph.serviceConfig.ExecStart}
      # Not one the editor has, nor one that is private already.
      env "$gitUnit" RELEASE_DISTRIBUTION=none JOSEPH_SERVER_ONLY_ENV=GIT_CONFIG_VALUE_1 ${gitSystem.joseph.serviceConfig.ExecStart}
      # Nor one that only looks like one of git's numbered settings.
      env "$gitUnit" RELEASE_DISTRIBUTION=none JOSEPH_SERVER_ONLY_ENV=GIT_CONFIG_VALUE_1_BACKUP ${gitSystem.joseph.serviceConfig.ExecStart} ||
        fail "the server did not start with a private name that only looks like git's"
      env "$unit" RELEASE_DISTRIBUTION=none JOSEPH_SERVER_ONLY_ENV=GIT_CONFIG_VALUE_0 ${system.joseph.serviceConfig.ExecStart}
      env "$unit" RELEASE_DISTRIBUTION=none "JOSEPH_SERVER_ONLY_ENV=*" ${system.joseph.serviceConfig.ExecStart}

      # The tmux server gets the auto-compact window the unit has now, and
      # not one the operator has made the server's alone.
      window=CLAUDE_CODE_AUTO_COMPACT_WINDOW
      held() { tmux -L joseph show-environment -g "$window" 2>/dev/null || true; }
      tmux -L joseph -f /dev/null new-session -d -s check sleep 600

      env "$unit" "$window=250000" ${system.joseph.serviceConfig.ExecStart}
      [ "$(held)" = "$window=250000" ] || fail "tmux was not given the window: $(held)"
      env "$unit" "$window=250000" "JOSEPH_SERVER_ONLY_ENV=OTHER, $window" ${system.joseph.serviceConfig.ExecStart}
      [ "$(held)" = "" ] || fail "tmux was given a window that is the server's alone"
      env "$unit" "$window=250000" ${system.joseph.serviceConfig.ExecStart}
      [ "$(held)" = "$window=250000" ] || fail "tmux was not given the window again: $(held)"
      env -u "$window" "$unit" ${system.joseph.serviceConfig.ExecStart}
      [ "$(held)" = "" ] || fail "tmux kept a window the unit no longer has"
      env ${lib.escapeShellArg "JOSEPH_SERVER_ONLY_ENV=${windowOwn.joseph.environment.JOSEPH_SERVER_ONLY_ENV}"} \
        "$window=250000" ${windowOwn.joseph.serviceConfig.ExecStart}
      [ "$(held)" = "" ] || fail "tmux was given a window the option makes the server's alone"
      env ${lib.escapeShellArg "JOSEPH_SERVER_ONLY_ENV=${windowOwn.joseph.environment.JOSEPH_SERVER_ONLY_ENV}"} \
        "$window=250000" JOSEPH_SERVER_ONLY_ENV=OTHER ${windowOwn.joseph.serviceConfig.ExecStart}
      [ "$(held)" = "" ] || fail "tmux was given a window the option makes the server's alone when a file sets the list"

      # tmux's client gets none of the unit's environment but what finds
      # the server.
      exec 8> "$TMPDIR/tmux-env" 9> "$TMPDIR/tmux-args"
      env FOR_THE_SERVER=made-up ${lib.escapeShellArg "JOSEPH_SERVER_ONLY_ENV=${watched.joseph.environment.JOSEPH_SERVER_ONLY_ENV}"} \
        FROM_A_FILE=made-up SECRET_KEY_BASE=made-up "$window=250000" ${watched.joseph.serviceConfig.ExecStart}
      [ "$(held)" = "$window=250000" ] || fail "the watched tmux was not given the window: $(held)"
      clients=$(grep -cx -- -- "$TMPDIR/tmux-env")
      [ "$clients" -ge 2 ] || fail "tmux ran $clients times"
      leaked=$(grep -vx -- -- "$TMPDIR/tmux-env" | cut -d= -f1 | sort -u | grep -vxE 'HOME|PATH|TMUX_TMPDIR|PWD|SHLVL|_' || true)
      [ -z "$leaked" ] || fail "tmux's client was given $(echo $leaked)"

      ! grep -E 'made-up|250000|\\062' "$TMPDIR/tmux-args" ||
        fail "a value is on tmux's command line"

      # Nor those of HOME, PATH and TMUX_TMPDIR when they are private. The
      # server's own client then looks for tmux in the folder it would use
      # without TMUX_TMPDIR, and so does this one.
      exec 8> "$TMPDIR/tmux-env" 9> "$TMPDIR/tmux-args"
      env -u TMUX_TMPDIR -i PATH="$PATH" ${lib.getExe pkgs.tmux} -L joseph -f /dev/null new-session -d -s elsewhere sleep 600
      env ${lib.escapeShellArg "JOSEPH_SERVER_ONLY_ENV=${watched.joseph.environment.JOSEPH_SERVER_ONLY_ENV}"} \
        JOSEPH_SERVER_ONLY_ENV=HOME,PATH,TMUX_TMPDIR "$window=240000" ${watched.joseph.serviceConfig.ExecStart}
      grep -qx -- -- "$TMPDIR/tmux-env" || fail "tmux did not run with HOME, PATH and TMUX_TMPDIR private"
      ! grep -xF -e "HOME=$HOME" -e "PATH=$PATH" -e "TMUX_TMPDIR=$TMUX_TMPDIR" "$TMPDIR/tmux-env" ||
        fail "tmux's client was given a private HOME, PATH or TMUX_TMPDIR"
      [ "$(env -u TMUX_TMPDIR -i PATH="$PATH" ${lib.getExe pkgs.tmux} -L joseph show-environment -g "$window")" = "$window=240000" ] ||
        fail "tmux in the folder the server would use was not updated"
      [ "$(held)" = "$window=250000" ] || fail "tmux in the private TMUX_TMPDIR was updated: $(held)"
      env -u TMUX_TMPDIR -i PATH="$PATH" ${lib.getExe pkgs.tmux} -L joseph kill-server
      exec 8>&- 9>&-
      tmux -L joseph kill-server

      # The rest of what agents get, copied into a tmux server that is
      # running, as `copy NAME=value...` with the unit's whole environment.
      # The list of names an earlier version kept goes.
      printf '%s\n' SERVICE_API_TOKEN > "$STATE_DIRECTORY/tmux-environment"
      env -i HOME="$HOME" PATH="$PATH" TMUX_TMPDIR="$TMUX_TMPDIR" tmux -L joseph -f /dev/null new-session -d -s check sleep 600
      server=(${
        lib.escapeShellArgs (
          lib.mapAttrsToList (name: value: "${name}=${toString value}") (removeAttrs server [ "PATH" ])
        )
      })
      # The start script runs the update and then the release, with a
      # folder for the release that a build can make.
      copy() { env "''${server[@]}" RELEASE_TMP="$RELEASE_TMP" "$@" ${system.joseph.serviceConfig.ExecStart}; }
      has() { [ "$(tmux -L joseph show-environment -g "$1" 2>/dev/null)" = "$1=$2" ] || fail "tmux has not $1=$2 $3"; }
      hasNot() { ! tmux -L joseph show-environment -g "$1" >/dev/null 2>&1 || fail "tmux has $1 $2"; }

      copy
      has DOCKER_HOST unix:///made/up.sock "from the unit"
      has LANG C.UTF-8 "from the unit"
      has "$window" 233000 "from the unit"

      # None of the server's own, whatever set it, and none the operator
      # has made private, by the option, by the variable or in a file.
      own=()
      for name in ${lib.escapeShellArgs serverNames}; do
        case "$name" in STATE_DIRECTORY | RELEASE_COOKIE) ;; *) own+=("$name=made-up") ;; esac
      done
      [ "''${#own[@]}" -ge 45 ] || fail "only ''${#own[@]} names were read from Joseph.ServerEnv"
      copy "''${own[@]}" RELEASE_COOKIE=made-up FROM_THE_FILE=made-up JOSEPH_SERVER_ONLY_ENV=OTHER,FROM_THE_FILE
      for name in ${lib.escapeShellArgs (serverNames ++ lib.attrNames own)} FROM_THE_FILE; do
        hasNot "$name" "which is the server's own"
      done
      ! tmux -L joseph show-environment -g | grep made-up || fail "tmux has a value of the server's own"
      [ ! -e "$STATE_DIRECTORY/tmux-environment" ] || fail "the list of names an earlier version kept is still there"
      # The release is told the same private names as tmux was kept from,
      # and tmux is done before the release starts.
      tr ', ' '\n\n' < "$SEEN.only" | grep -qx FROM_THE_FILE || fail "the release was not told of the file's private name"
      [ -s "$SEEN.tmux" ] || fail "tmux had nothing for agents when the release started"
      ! grep -q made-up "$SEEN.tmux" || fail "tmux had a private value when the release started"

      # A name made private after it was copied goes.
      copy LATER_PRIVATE=1
      has LATER_PRIVATE 1 "from a file"
      copy LATER_PRIVATE=1 JOSEPH_SERVER_ONLY_ENV=LATER_PRIVATE
      hasNot LATER_PRIVATE "though it is private now"

      # Git's numbered settings go together. With one of them private the
      # launcher gives an agent the others, and tmux none.
      git=(GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=Server
        GIT_CONFIG_KEY_1=http.extraHeader GIT_CONFIG_VALUE_1=made-up)
      copy "''${git[@]}"
      has GIT_CONFIG_VALUE_1 made-up "with none of git's private"
      copy "''${git[@]}" JOSEPH_SERVER_ONLY_ENV=GIT_CONFIG_VALUE_1
      for name in COUNT KEY_0 VALUE_0 KEY_1 VALUE_1; do
        hasNot "GIT_CONFIG_$name" "with one of git's private"
      done
      # A private name that only looks like one of them leaves them be.
      copy "''${git[@]}" GIT_CONFIG_VALUE_1_BACKUP=made-up JOSEPH_SERVER_ONLY_ENV=GIT_CONFIG_VALUE_1_BACKUP
      has GIT_CONFIG_VALUE_1 made-up "with a private name that only looks like git's"
      hasNot GIT_CONFIG_VALUE_1_BACKUP "which is private"

      # An EnvironmentFile overrides Nix for tmux as it does for the server,
      # and one that changes reaches tmux at the next start. The values
      # arrive as they are, whatever is in them.
      copy DOCKER_HOST=unix:///from/the/file.sock TASK_TOKEN=first
      has DOCKER_HOST unix:///from/the/file.sock "from the file"
      has TASK_TOKEN first "from the file"
      # The release starts with tmux updated, so no agent it starts at boot
      # gets the value before.
      copy TASK_TOKEN=rotated
      grep -qx TASK_TOKEN=rotated "$SEEN.tmux" || fail "tmux had not the new value when the release started"
      odd=$'~/it\'s "odd" $HOME #{pid} ; } \\n \\\n  second line\t# \xc3\xa9'
      copy TASK_TOKEN="$odd" EMPTY=
      has EMPTY "" "from the file"
      tmux -L joseph new-session -d -s odd 'printf %s "$TASK_TOKEN" > "$HOME/odd.new"; mv "$HOME/odd.new" "$HOME/odd"'
      for _ in $(seq 50); do [ -e "$HOME/odd" ] && break; sleep 0.1; done
      printf '%s' "$odd" | cmp - "$HOME/odd" || fail "a session was given another value"
      has DOCKER_HOST unix:///made/up.sock "from the unit again"
      copy
      hasNot TASK_TOKEN "which the file no longer sets"
      hasNot EMPTY "which the file no longer sets"

      # tmux's message log has no value in it: neither those just copied,
      # nor what it held before from a server that kept a log. The session
      # that was running goes on.
      logged() { tmux -L joseph show-messages | grep "$1"; }
      tmux -L joseph set-option -s message-limit 1000
      printf 'set-environment -g TASK_TOKEN logged-before\n' | tmux -L joseph source-file -
      logged logged-before >/dev/null || fail "tmux logs no commands, so this check shows nothing"
      pane=$(tmux -L joseph display-message -p -t check '#{pane_pid}')
      copy TASK_TOKEN=logged-now
      has TASK_TOKEN logged-now "from the file"
      # Raised first, so that reading the log is not what empties it.
      tmux -L joseph set-option -s message-limit 1000
      ! logged 'logged-\|TASK_TOKEN\|DOCKER_HOST' || fail "tmux's message log has what was copied"
      [ "$(tmux -L joseph display-message -p -t check '#{pane_pid}')" = "$pane" ] || fail "the running session was disturbed"
      # Nor when tmux refuses the variables. When it cannot be told to keep
      # no log, it is given none, but one made private since still goes and
      # the others stay as they were. The release starts either way.
      watchedCopy() { env "''${server[@]}" RELEASE_TMP="$RELEASE_TMP" "$@" ${watched.joseph.serviceConfig.ExecStart}; }
      printf 'set-environment -g TASK_TOKEN logged-before\n' | tmux -L joseph source-file -
      rm -f "$SEEN"
      touch "$HOME/refuse-source-file"
      watchedCopy TASK_TOKEN=logged-now 2>/dev/null
      rm "$HOME/refuse-source-file"
      [ -e "$SEEN" ] || fail "the release did not start when tmux refused the variables"
      tmux -L joseph set-option -s message-limit 1000
      ! logged logged- || fail "tmux's message log has values after a copy it refused"
      copy TASK_TOKEN=was-public STAYS=as-it-was
      tmux -L joseph set-option -s message-limit 1000
      rm -f "$SEEN"
      touch "$HOME/refuse-set-option"
      watchedCopy TASK_TOKEN=logged-now STAYS=logged-now JOSEPH_SERVER_ONLY_ENV=TASK_TOKEN 2>/dev/null
      rm "$HOME/refuse-set-option"
      [ -e "$SEEN" ] || fail "the release did not start when tmux kept its log"
      ! logged logged- || fail "tmux was given values while it kept a log"
      hasNot TASK_TOKEN "which was made private while tmux kept its log"
      has STAYS as-it-was "while tmux kept its log"

      # A tmux that does not answer is reported, unlike one that is not
      # there. It goes on once that is said, since the stand-in for the
      # release asks it too.
      pid=$(tmux -L joseph display-message -p '#{pid}')
      rm -f "$SEEN"
      kill -STOP "$pid"
      copy 2> "$HOME/unanswered" &
      for _ in $(seq 200); do
        if grep -q "tmux did not answer" "$HOME/unanswered" || [ -e "$SEEN" ]; then break; fi
        sleep 0.1
      done
      kill -CONT "$pid"
      wait "$!" || fail "the start script failed when tmux did not answer"
      grep -q "tmux did not answer" "$HOME/unanswered" || fail "nothing was said of a tmux that did not answer"
      [ -e "$SEEN" ] || fail "the release did not start when tmux did not answer"
      copy

      # PATH is not copied: tmux takes it from whoever starts a session.
      copy PATH="$PATH:/made/up"
      ! tmux -L joseph show-environment -g PATH | grep /made/up || fail "tmux was given the unit's PATH"
      tmux -L joseph kill-server

      # A variable that a tmux server started after the script took from the
      # server goes too, once the unit no longer has it.
      copy TAKEN_AWAY=1
      env -i HOME="$HOME" PATH="$PATH" TMUX_TMPDIR="$TMUX_TMPDIR" TAKEN_AWAY=1 \
        tmux -L joseph -f /dev/null new-session -d -s check sleep 600
      has TAKEN_AWAY 1 "from the server that started it"
      copy
      hasNot TAKEN_AWAY "which the unit no longer has"

      # At the first start of this version there is no list of what was
      # copied before, and a script of the host's may have copied names
      # the unit no longer has, or that are private now. They go all the
      # same, and so do the server's own names.
      for entry in OLD_HOST_VAR=1 FROM_THE_FILE=made-up RELEASE_COOKIE=made-up JOSEPH_URL=made-up; do
        tmux -L joseph set-environment -g "''${entry%%=*}" "''${entry#*=}"
      done
      copy FROM_THE_FILE=made-up JOSEPH_SERVER_ONLY_ENV=OTHER,FROM_THE_FILE
      for name in OLD_HOST_VAR FROM_THE_FILE RELEASE_COOKIE JOSEPH_URL; do
        hasNot "$name" "which a script before this one copied"
      done
      has PWD "$PWD" "which tmux took when it started"

      # A tmux server that the server started with one of git's numbered
      # settings private has the others, renumbered
      # (Joseph.ServerEnv.child/1). The next start takes them away, as the
      # launcher gives an agent its own.
      tmux -L joseph kill-server
      env -i HOME="$HOME" PATH="$PATH" TMUX_TMPDIR="$TMUX_TMPDIR" GIT_CONFIG_COUNT=2 \
        GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0="Review Fixture" \
        GIT_CONFIG_KEY_1=user.email GIT_CONFIG_VALUE_1=server@example.org \
        tmux -L joseph -f /dev/null new-session -d -s check sleep 600
      has GIT_CONFIG_VALUE_0 "Review Fixture" "from the server that started it"
      env "''${server[@]}" "$gitUnit" ${
        lib.escapeShellArgs (lib.mapAttrsToList (name: value: "${name}=${value}") gitSystem.joseph.environment)
      } RELEASE_TMP="$RELEASE_TMP" ${gitSystem.joseph.serviceConfig.ExecStart}
      for name in COUNT KEY_0 VALUE_0 KEY_1 VALUE_1 KEY_2 VALUE_2; do
        hasNot "GIT_CONFIG_$name" "with one of git's private"
      done
      tmux -L joseph kill-server

      # What agents run starts an Erlang runtime that does not listen,
      # whatever the agent's environment says, and whose cookie, on its
      # command line, is no word anyone knows.
      had() { grep -q "^$1=" "$HOME/cli-env"; }
      value() { sed -n "s/^$1=//p" "$HOME/cli-env"; }
      for command in mcp signal permission login phone; do
        env RELEASE_DISTRIBUTION=sname RELEASE_COOKIE=known "ERL_AFLAGS=-sname x" "ERL_FLAGS=-sname x" \
          "ERL_ZFLAGS=-sname x" "ERL_OTP29_FLAGS=-sname x" "ELIXIR_ERL_OPTIONS=-sname x" \
          RELEASE_VM_ARGS=/made/up/vm.args ERL_CRASH_DUMP=/made/up/dump ${cli}/bin/joseph "$command" an-argument
        [ "$(cat "$HOME/cli-args")" = "$(printf '%s\n' eval 'Joseph.CLI.main()')" ] || fail "joseph $command ran $(cat "$HOME/cli-args")"
        [ "$(value JOSEPH_CLI_COMMAND)" = "$command" ] || fail "joseph $command was not told its command"
        [ "$(value JOSEPH_CLI_ARG)" = an-argument ] || fail "joseph $command was not told its argument"
        [ "$(value RELEASE_DISTRIBUTION)" = none ] || fail "joseph $command has distribution on"
        for flags in ERL_AFLAGS ERL_FLAGS ERL_ZFLAGS ERL_OTP29_FLAGS ELIXIR_ERL_OPTIONS RELEASE_VM_ARGS; do
          ! had "$flags" || fail "joseph $command was given $flags"
        done
        had ERL_CRASH_DUMP || fail "joseph $command lost a variable that is not a flag"
        cookie=$(value RELEASE_COOKIE)
        [ "$cookie" != none ] && [ "$cookie" != known ] || fail "joseph $command has the cookie $cookie"
        [ "''${#cookie}" -ge 64 ] || fail "joseph $command has a short cookie"
        [ "$cookie" != "''${last-}" ] || fail "joseph $command has the cookie of the one before"
        last=$cookie
      done
      # Anything else goes to the release as it is.
      env RELEASE_COOKIE=kept ${cli}/bin/joseph start --an-option
      [ "$(cat "$HOME/cli-args")" = "$(printf '%s\n' start --an-option)" ] || fail "joseph start ran $(cat "$HOME/cli-args")"
      [ "$(value RELEASE_COOKIE)" = kept ] || fail "joseph start changed the cookie"
      touch $out
    ''
)
