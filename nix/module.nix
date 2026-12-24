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
  # The script runs as root with an empty environment (env -i), so
  # nothing in services.joseph.environment, such as BASH_ENV or
  # LD_PRELOAD, reaches it; the ID comes as its one argument, and a
  # missing or empty one fails the start.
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
        handles HTTPS. Login links and the addresses of tasks' files
        areas are made from it.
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

    claude = {
      autoCompactWindow = mkOption {
        type = types.nullOr (types.addCheck types.int (n: n >= 100000) // {
          description = "integer of at least 100000";
        });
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
        example = lib.literalExpression "pkgs.codex";
        description = ''
          The Codex package. It is added to the PATH of the server and its
          agents and is the command the harness runs. Left unset, `codex`
          is looked for on the PATH.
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
          `copilot` is looked for on the PATH.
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
          is looked for on the PATH.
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
            weather at `place`, or a question of general knowledge.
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
              The place the weather is for, as it is said in the answer.
              With no place there is no weather answer. The name is not
              sent anywhere.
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
          Where the editor keeps its settings and the extensions the user
          installs. Under the default, systemd makes it.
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

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = lib.literalExpression ''{ JOSEPH_DEFAULT_TIME_ZONE = "America/Toronto"; }'';
      description = ''
        Further environment variables for the server and its agents.
        Agents get them all except those whose names are the server's
        own, which begin `JOSEPH_`, `PHX_` or `RELEASE_` (the settings
        below among them), so give a variable meant for tasks, such as
        `DOCKER_HOST` or a toolchain's, another name
        (`Joseph.ServerEnv`; docs/configuration.md).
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
        ];

        systemd.services.joseph = {
          description = "Joseph";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];

          # jq is for the status line command that saves Claude Code's
          # plan usage (Joseph.Usage.ClaudeCode).
          path = [
            pkgs.tmux
            pkgs.git
            pkgs.coreutils
            pkgs.jq
          ]
          ++ lib.optional (cfg.codex.enable && cfg.codex.package != null) cfg.codex.package
          ++ lib.optional (cfg.copilot.enable && cfg.copilot.package != null) cfg.copilot.package
          ++ lib.optional (cfg.opencode.enable && cfg.opencode.package != null) cfg.opencode.package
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
          // lib.optionalAttrs (cfg.claude.autoCompactWindow != null) {
            CLAUDE_CODE_AUTO_COMPACT_WINDOW = toString cfg.claude.autoCompactWindow;
          }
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
            # Agents take their environment from the tmux server, which
            # outlives the service and keeps the one it started with. Copy
            # the auto-compact window into it at each start, so sessions
            # started afterwards get the current value (or none, when it was
            # taken away). Sessions already running keep theirs.
            ExecStartPost = [
              (pkgs.writeShellScript "joseph-tmux-auto-compact-window" ''
                tmux=${lib.getExe pkgs.tmux}
                "$tmux" -L joseph has-session 2>/dev/null || exit 0
                ${
                  let
                    value = config.systemd.services.joseph.environment.CLAUDE_CODE_AUTO_COMPACT_WINDOW or null;
                  in
                  if value == null then
                    ''"$tmux" -L joseph set-environment -g -u CLAUDE_CODE_AUTO_COMPACT_WINDOW || true''
                  else
                    ''"$tmux" -L joseph set-environment -g CLAUDE_CODE_AUTO_COMPACT_WINDOW ${lib.escapeShellArg value} || true''
                }
              '')
            ];
          };
        };
      }

      (mkIf cfg.editor.enable {
        systemd.services.joseph.environment = {
          JOSEPH_EDITOR_SOCKET = editorSocket;
          JOSEPH_EDITOR_RESTART_FILE = editorRestartFile;
          JOSEPH_EDITOR_RUN_FILE = editorRunFile;
          JOSEPH_EDITOR_HOLD_FILE = editorHoldFile;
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
          ++ cfg.extraPackages;

          # The editor's terminal gets what a task's shell gets.
          environment = cfg.environment;

          script = ''
            export PATH="$PATH:$HOME/.nix-profile/bin:/etc/profiles/per-user/$USER/bin:/run/wrappers/bin:/run/current-system/sw/bin"
            # The editor does not start over a socket a killed one left behind.
            rm -f ${lib.escapeShellArg editorSocket}
            exec ${cfg.editor.package}/bin/openvscode-server ${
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
            # As root ("+") and with an empty environment, before each
            # start: this run's ID, where the server reads it and its user
            # cannot write it.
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
            // whisperServer dictation.whisper.package dictation.whisper.model dictation.whisper.port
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
            // whisperServer dictation.whisper.package dictation.interim.model dictation.interim.port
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
