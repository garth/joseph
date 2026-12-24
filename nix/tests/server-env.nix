# Check of what the server's unit and the editor's unit are given. The
# units are evaluated: the editor gets the operator's variables less the
# server's own, and the server is told the names that are its alone. The
# server's start script and the script that updates the tmux server are
# also run, with a stand-in for the release, since what they do depends on
# an environment that a systemd `EnvironmentFile` can change after Nix has
# finished. Run with `nix build .#checks.<system>.server-env`.
{ nixpkgs, pkgs }:
let
  inherit (nixpkgs) lib;

  # What the start script hands to the release.
  release = pkgs.writeShellScriptBin "joseph" ''
    printf '%s' "$RELEASE_COOKIE" > "$SEEN"
  '';

  evaluate =
    joseph:
    (lib.nixosSystem {
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        ../module.nix
        {
          services.joseph = {
            enable = true;
            package = release;
            editor.enable = true;
            editor.package = pkgs.hello;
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
      ];
    }).config.systemd.services;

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

  system = evaluate {
    environment = own // {
      DOCKER_HOST = "unix:///made/up.sock";
    };
    serverOnlyEnvironment = [ "SERVICE_API_TOKEN" ];
  };

  editor = system.joseph-editor.environment;
  server = system.joseph.environment;

  # Git exits with an error when a numbered setting is missing.
  git =
    (evaluate {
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
    }).joseph-editor.environment;

  gitSettings = lib.filterAttrs (name: _value: lib.hasPrefix "GIT_CONFIG_" name) git;

  failures = lib.filter (c: !c.ok) [
    {
      name = "the editor gets the operator's other variables";
      ok = (editor.DOCKER_HOST or null) == "unix:///made/up.sock";
    }
    {
      name = "the editor gets none of the server's own";
      ok = lib.intersectLists (lib.attrNames own) (lib.attrNames editor) == [ ];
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
    {
      name = "the editor's git settings stay whole without the private one";
      ok =
        gitSettings == {
          GIT_CONFIG_COUNT = "2";
          GIT_CONFIG_KEY_0 = "user.name";
          GIT_CONFIG_VALUE_0 = "Server";
          GIT_CONFIG_KEY_1 = "user.email";
          GIT_CONFIG_VALUE_1 = "server@example.org";
        };
    }
  ];
in
pkgs.runCommand "joseph-server-env-check" { nativeBuildInputs = [ pkgs.tmux ]; } (
  if failures != [ ] then
    "echo ${lib.escapeShellArg (lib.concatMapStringsSep ", " (c: c.name) failures)} >&2; exit 1"
  else
    ''
      fail() { echo "$1" >&2; exit 1; }

      export HOME=$TMPDIR USER=joseph STATE_DIRECTORY=$TMPDIR/state RELEASE_TMP=$TMPDIR/release
      export SEEN=$TMPDIR/seen TMUX_TMPDIR=$TMPDIR
      mkdir -p "$STATE_DIRECTORY"

      # The cookie is on the Erlang runtime's command line, so it is only a
      # public word when nothing checks it. The release reads
      # RELEASE_DISTRIBUTION when it starts, and so must this.
      start() {
        rm -f "$SEEN"
        env "$@" ${system.joseph.serviceConfig.ExecStart}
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

      # The tmux server gets the auto-compact window the unit has now, and
      # not one the operator has made the server's alone.
      window=CLAUDE_CODE_AUTO_COMPACT_WINDOW
      held() { tmux -L joseph show-environment -g "$window" 2>/dev/null || true; }
      tmux -L joseph -f /dev/null new-session -d -s check sleep 600

      env "$window=250000" ${lib.head system.joseph.serviceConfig.ExecStartPost}
      [ "$(held)" = "$window=250000" ] || fail "tmux was not given the window: $(held)"
      env "$window=250000" "JOSEPH_SERVER_ONLY_ENV=OTHER, $window" ${lib.head system.joseph.serviceConfig.ExecStartPost}
      [ "$(held)" = "" ] || fail "tmux was given a window that is the server's alone"
      env "$window=250000" ${lib.head system.joseph.serviceConfig.ExecStartPost}
      env -u "$window" ${lib.head system.joseph.serviceConfig.ExecStartPost}
      [ "$(held)" = "" ] || fail "tmux kept a window the unit no longer has"

      tmux -L joseph kill-server
      touch $out
    ''
)
