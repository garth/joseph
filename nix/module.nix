# NixOS module for the Joseph server.
#
#   services.joseph.enable = true;
#
# Workers run on the host as `services.joseph.user`, with that user's
# tools and logins. To give them yours, set `user` to your own account.
{
  config,
  lib,
  pkgs,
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
        description = "The path of a checkout of the repository that the user can write to.";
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
          the checkout, pushes the branch and opens a pull request. Tasks
          cannot work on the default branch. Use it for a repository
          whose changes should all be reviewed.

          `direct`: every task works on the default branch, one task at a
          time, in a clone that Joseph keeps under `paths.workspaces`.
          The clone is brought up to date with the remote before each
          task starts, and the task commits and pushes to the default
          branch, with no pull request. Use it for a repository where
          each piece of work builds on the last, such as a log. The
          repository needs a remote.

          `mixed`: both, and Joseph chooses for each task. A
          task gets a branch of its own unless Joseph asks for
          the default branch.

          `null` leaves it to `workspaces.git_mode` in Joseph's
          AGENTS.md, which is `mixed` unless set.
        '';
      };
    };
  };

  start = pkgs.writeShellScript "joseph-start" ''
    set -eu
    umask 077

    # Made once and kept: the key that signs sessions and agents' tokens,
    # and the cookie the release wants.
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
    RELEASE_COOKIE="$(secret release_cookie)"
    export SECRET_KEY_BASE RELEASE_COOKIE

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
        handles HTTPS. Login links are made from it.
      '';
    };

    origins = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "https://joseph.example"
        "//10.0.0.5"
      ];
      description = "Further origins that may open the web app's sockets.";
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
          Where the git worktrees of tasks are made, and the clone that
          each repository's direct lane works in.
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
          The vault: what is worth keeping (named workspaces, artefacts
          and schedules), each kind in a folder of its own. Point a sync
          or backup tool at it.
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
    };

    repos = mkOption {
      type = types.attrsOf (types.either types.path repoOptions);
      default = { };
      example = lib.literalExpression ''
        {
          albaticket = "/home/garth/src/albaticket";
          joseph = {
            path = "/home/garth/src/joseph";
            mode = "branch";
          };
          fitness = {
            path = "/home/garth/src/fitness";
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
      example = lib.literalExpression "[ pkgs.claude-code ]";
      description = "Packages added to the PATH of the server and its agents.";
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = lib.literalExpression ''{ JOSEPH_DEFAULT_TIME_ZONE = "America/Toronto"; }'';
      description = ''
        Further environment variables for the server and its agents.
        These have no option of their own: `JOSEPH_DEFAULT_TIME_ZONE`,
        the IANA zone a schedule is made in when no browser has reported
        one; `JOSEPH_IDLE_WINDOW`, the seconds a page of the app counts as
        in use after it was last touched (120), while which no
        notification is pushed; and `JOSEPH_UPLOAD_MAX_MB` (25),
        `JOSEPH_UPLOAD_MAX_FILES` (10) and `JOSEPH_UPLOAD_TYPES` (any
        type; extensions such as `.png,.pdf`), the limits on files
        attached to a message.
      '';
    };
  };

  config = mkIf cfg.enable {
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
    ];

    systemd.services.joseph = {
      description = "Joseph";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];

      path = [
        pkgs.tmux
        pkgs.git
        pkgs.coreutils
      ]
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
        JOSEPH_RUNTIME_DIR = "/run/joseph/sessions";
        JOSEPH_MCP_SOCKET = "/run/joseph/mcp.sock";
        JOSEPH_CLI = "${cfg.package}/bin/joseph";
        JOSEPH_REPOS = repos;
        JOSEPH_REPO_MODES = repoModes;
        RELEASE_TMP = "/run/joseph/release";
        RELEASE_DISTRIBUTION = "none";
        LANG = "C.UTF-8";
      }
      // lib.optionalAttrs (cfg.pushContact != null) { JOSEPH_PUSH_CONTACT = cfg.pushContact; }
      // lib.optionalAttrs (cfg.url != null) { JOSEPH_URL = cfg.url; }
      // cfg.environment;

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
      };
    };
  };
}
