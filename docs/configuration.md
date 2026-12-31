# Configuration reference

Every setting in one place: the NixOS module's options, the environment variables behind them, Joseph's delegation policy, how tasks work on a repository, and the addresses of the web app's pages. [setup.md](setup.md) has the install itself.

## NixOS module options

The options of `services.joseph`. [Install on NixOS](setup.md#install-on-nixos) has an example.

| Option | Default | What it is |
| --- | --- | --- |
| `enable` | `false` | Runs the server as a systemd service. |
| `package` | the flake's package | The Joseph release. |
| `claude.package` | the flake's `claude-code` | The Claude Code package, added to the `PATH` and run as the harness's command (`JOSEPH_CLAUDE_COMMAND`). The flake pins its version: see [Harness versions](setup.md#harness-versions). `null` looks for `claude` on the `PATH`, and is the default when `nix/module.nix` is imported without the flake. |
| `gh.package` | `pkgs.gh` | GitHub's CLI, added to the `PATH`. Workers open their pull requests with it and the server looks up a task's pull request with it. `null` leaves it to a `gh` the user has installed. |
| `installHarnesses` | `true` | Also put `claude.package`, the packages of the other harnesses that are turned on and `gh.package` on the system `PATH`, so that the service's user can log in to each with the build the server runs. A command that the host's own `environment.systemPackages` has stays the one on the system `PATH`. |
| `nginx.enable` | `false` | Put nginx in front of the web app as the virtual host `host`, with the websockets and hour-long timeouts it needs. The certificate goes on `services.nginx.virtualHosts.<host>` and is yours to give, and so is opening port 443. See [Behind a reverse proxy](setup.md#behind-a-reverse-proxy). |
| `user`, `group` | `joseph` | The account the server and every agent run as. The default is a system account made for Joseph, which has no Claude Code login. Name your own account to let agents work as you. |
| `listenAddress` | `127.0.0.1` | The address the web app listens on. |
| `port` | `4000` | The port the web app listens on. |
| `host` | `localhost` | The host name browsers use. It goes into login links. |
| `url` | `null` | The address browsers use, when it is not `http://<host>:<port>`, for example `https://joseph.example` behind a reverse proxy that handles HTTPS. Login links and the addresses of tasks' files are made from it. |
| `origins` | `[ ]` | Further origins that may open the app's sockets, for when it is reached by more than one address, for example behind a reverse proxy and at `http://localhost:4000` on the machine itself. An origin is matched exactly, scheme, host and port: one written without a scheme or a port (`//10.0.0.5`) takes those of `url`. |
| `paths.database` | `/var/lib/joseph/joseph.db` | The SQLite database. |
| `paths.scratch` | `/var/lib/joseph/scratch` | Where scratch areas are made. |
| `paths.workspaces` | `/var/lib/joseph/workspaces` | Where task worktrees are made, each at `<paths.workspaces>/<repo>/worktrees/<branch>-<id>`. The repositories of sandboxed tasks are at `<paths.workspaces>/.sandboxed/<repo>/<branch>-<id>`, a folder that may hold nothing else. A good place for each listed checkout too, at `<paths.workspaces>/<repo>/repo`, so that one folder holds a repository and its worktrees; the server does not require it. |
| `paths.files` | `/var/lib/joseph/files` | Where each task's files area is made. The web app serves it at `/files`. |
| `paths.uploads` | `/var/lib/joseph/uploads` | Where the files you attach to messages are kept. The web app serves them at `/uploads`. Keep it outside `paths.workspaces`, `paths.scratch` and every repository. See [Attaching files](using.md#attaching-files). |
| `paths.vault` | `/var/lib/joseph/vault` | The vault: what is worth keeping, each kind in a folder of its own. Point a sync or backup tool at it. |
| `paths.config` | `/var/lib/joseph/config` | The folder that holds Joseph's `AGENTS.md`. |
| `paths.sandboxes` | `/var/lib/joseph/sandboxes` | Where the home folder of each task that runs in the sandbox is made, with its own `/tmp` beside it. Keep it outside the vault, the workspaces and every repository. |
| `repos` | `{ }` | The repositories tasks may work on, by name. Each is the path of a checkout the user can write to, or a set with that `path` and a `mode`: `branch`, `direct` or `mixed`. Under `direct` and `mixed`, tasks on the direct lane work in that checkout itself. See [Git modes](#git-modes). |
| `secretKeyBaseFile` | `null` | A file with the key that signs browser sessions and agents' tokens. When unset, a key is made on first start and kept in `/var/lib/joseph`. |
| `pushContact` | `null` | A `mailto:` or `https:` address sent with notifications, so a push service can reach whoever runs the server. Some services refuse a made-up one. |
| `extraPackages` | `[ ]` | Packages added to the `PATH` of the server and its agents. |
| `claude.autoCompactWindow` | `233000` | The auto-compact window in tokens for Claude Code sessions, passed as `CLAUDE_CODE_AUTO_COMPACT_WINDOW`. Claude Code compacts 33000 tokens below the window (20000 kept for the reply, a 13000 margin), so 233000 compacts at about 200000. Claude Code 2.1.331 sends no window for Opus 5.5 and Haiku 5.5, so without this they use the whole 1M window and compact at 967000. The least Claude Code accepts is 100000. The variable overrides `autoCompactWindow` in any settings file, `/autocompact` and `--autocompact`. `null` sets nothing. See [Compaction of Claude Code sessions](#compaction-of-claude-code-sessions). |
| `claude.loginDir` | `null` | A folder that holds Claude Code's sign-in and nothing else. The server tells every Claude Code session it starts to keep the sign-in there, and a sandboxed one is given that folder and no other part of Claude Code's own. Sets `JOSEPH_CLAUDE_LOGIN_DIR`. The folder has to be made and filled by hand, and a sandboxed Claude Code task does not start while it fails the server's check: see [Claude Code's sign-in](setup.md#claude-codes-sign-in). |
| `claude.guardRefusals` | `false` | Load Claude Code's guard for mods (`sec-default@builtin`) through a file in `/etc/claude-code/managed-settings.d`, so that a connector call you refuse stays refused when a mod would allow it. Turn it on when the policy has [`connectors`](#connectors-that-ask-first). Managed settings hold for every user of the machine, and the guard passes over some hooks of the mods they install, such as those on the system prompt. |
| `codex.enable` | `true` | Offer OpenAI's Codex CLI as the harness `codex` when it is found. `false` never offers it. See [Codex](harnesses.md#codex). |
| `codex.package` | the flake's `codex` | The Codex package, added to the `PATH` and run as the harness's command. The flake pins its version: see [Harness versions](setup.md#harness-versions). `null` looks for `codex` on the `PATH`, and is the default when `nix/module.nix` is imported without the flake. |
| `codex.loginDir` | `null` | A folder that holds the sign-in sandboxed Codex agents share (`auth.json`) and nothing else, closed to everybody else (mode 0700) and filled once with `CODEX_HOME=<the folder> codex login`. Codex outside the sandbox keeps your own sign-in. Without it a Codex task that must be sandboxed does not start. Sets `JOSEPH_CODEX_LOGIN_DIR`. See [Codex's sign-in](setup.md#codexs-sign-in). |
| `codex.models`, `codex.efforts` | `[ ]` | The models and effort levels a Codex session may ask for. Empty, they come from Codex's own catalogue for the account it is logged in with. |
| `codex.sandbox` | `workspace-write` | The sandbox Codex workers run commands in: `read-only`, `workspace-write` or `danger-full-access`, or `null` for Codex's own setting. |
| `codex.approvalPolicy` | `on-request` | When a Codex worker asks for approval: `on-request` or `never`, or `null` for Codex's own setting. |
| `codex.approvalsReviewer` | `auto_review` | Who decides a Codex worker's approval requests: `auto_review`, Codex's automatic reviewer, or `user`, which sends each one to the web app. `null` leaves it to Codex. |
| `copilot.enable` | `true` | Offer GitHub Copilot CLI as the harness `copilot` when it is found. `false` never offers it. See [GitHub Copilot](harnesses.md#github-copilot). |
| `copilot.package` | `null` | The Copilot CLI package (`joseph.packages.${system}.github-copilot-cli`, whose version [the flake pins](setup.md#harness-versions), or `pkgs.github-copilot-cli` with its licence allowed), added to the `PATH` and run as the harness's command. Unset, `copilot` is looked for on the `PATH`. |
| `copilot.models`, `copilot.efforts` | `[ ]` | The models and effort levels a Copilot session may ask for. Empty, they are the ones Copilot lists for the account it is signed in with. |
| `copilot.permissions` | `allow-tools` | How Copilot workers run: `allow-tools` (every tool and address without asking, files outside the task's folders asked about), `allow-all` (nothing asked) or `ask` (Copilot's own rules, which ask before most edits and commands). |
| `copilot.blockForcePush` | `true` | Refuse Copilot workers a force push in every mode: `git push` with `--force`, `-f`, `--force-with-lease`, `--force-if-includes`, a `+` refspec or `--no-verify`, and, through git hooks of the server's, any push that would not fast-forward a remote branch, would change a remote tag or other ref that is not a branch, or would delete one. |
| `opencode.enable` | `true` | Offer OpenCode as the harness `opencode` when it is found. `false` never offers it. See [OpenCode](harnesses.md#opencode). |
| `opencode.package` | `null` | The OpenCode package (`joseph.packages.${system}.opencode`, whose version [the flake pins](setup.md#harness-versions), or `pkgs.opencode`), added to the `PATH` and run as the harness's command. Unset, `opencode` is looked for on the `PATH`. |
| `opencode.models`, `opencode.efforts` | `[ ]` | The models and effort levels an OpenCode session may ask for: models named `provider/model` as OpenCode names them, and efforts that are the models' variants. Empty, they are the ones OpenCode lists for the providers it is signed in to or has configured, local servers included (see [Local models](harnesses.md#local-models)). |
| `opencode.permissions` | `auto` | How OpenCode workers run: `auto` (OpenCode's `--auto`, which allows whatever OpenCode's own rules do not refuse; no sandbox) or `ask` (OpenCode's own rules, with each question sent to the web app as a permission request). |
| `opencode.blockForcePush` | `true` | Refuse OpenCode workers a force push in either mode, with the same checks as `copilot.blockForcePush` except Copilot's `--deny-tool` rules. |
| `dictation.enable` | `false` | Speech to text in the message box. It and the other `dictation` options are in [Dictation](dictation.md#turning-it-on). |
| `speech.enable` | `false` | A voice made on the server that reads Joseph's replies aloud, as `joseph-speech.service`. Without it nothing is read aloud, unless a device has been set to use its own voice. See [Reading aloud](setup.md#reading-aloud). |
| `speech.voices` | `northern_english_male` | The voices that can be chosen in the settings, by name, each with a `model` (Piper's `.onnx` file) and a `config` (its `.onnx.json`). The default one stays when others are added. |
| `speech.voice` | `"northern_english_male"` | The voice that reads until another is chosen in the settings. |
| `speech.port` | `8785` | The port `joseph-speech` listens on, on 127.0.0.1. |
| `speech.threads` | `4` | CPU threads used while speech is made. |
| `sshDestination` | `null` | Where the command copied by a workspace's **Open in terminal** button logs in over SSH, as `user@host`. Unset, it is `user` at `host`. See [Opening a workspace in a terminal](using.md#opening-a-workspace-in-a-terminal). |
| `gitHosts` | `[ ]` | Hosts the server's own git may fetch from, besides github.com, gitlab.com, codeberg.org and bitbucket.org, such as `[ "git.example.com" ]`. A repository whose remote is on another host needs it here. Sets `JOSEPH_GIT_HOSTS`. See [How the server uses git](setup.md#how-the-server-uses-git). |
| `sandbox.enable` | `false` | Whether tasks can be run in a sandbox. By itself it changes nothing: the `sandbox` section of `AGENTS.md` says which tasks are. See [Running tasks in a sandbox](setup.md#running-tasks-in-a-sandbox). |
| `sandbox.package` | `pkgs.bubblewrap` | The bubblewrap that makes the sandbox. |
| `sandbox.claudeTokenFile` | `null` | A file holding a token that a sandboxed Claude Code signs in with (`claude setup-token` makes one) when there is no `claude.loginDir`. Such a token does not reach the connectors of your claude.ai account. Sets `JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE`. |
| `sandbox.copilotTokenFile` | `null` | A file holding the token a sandboxed Copilot signs in with: a fine-grained personal access token (`github_pat_`) whose only permission is Copilot Requests. Without it, or with a token of another kind, a Copilot task that must be sandboxed does not start. Sets `JOSEPH_SANDBOX_COPILOT_TOKEN_FILE`. See [Copilot's token](setup.md#copilots-token). |
| `sandbox.opencodeAuthFile` | `null` | A file holding what `opencode auth export` printed, which a sandboxed OpenCode imports at each start: API keys and GitHub Copilot's sign-in only. Without it, or with a sign-in in it of another kind or that OpenCode could not import, an OpenCode task that must be sandboxed does not start. Sets `JOSEPH_SANDBOX_OPENCODE_AUTH_FILE`. See [OpenCode's sign-in](setup.md#opencodes-sign-in). |
| `sandbox.memoryMax` | `"25%"` | The memory one sandboxed task may hold, over everything it runs at once, with no swap: a share of the machine's such as `"25%"`, or a size such as `"8G"`. A program that takes a task past it is stopped and the rest of the task carries on. A task may also have 8192 processes and threads at once. `null` sets no limit, and then `sandbox.memoryTotal` does nothing either. While it is set the module keeps the server user's systemd manager running (lingering). Sets `JOSEPH_SANDBOX_MEMORY_MAX` and `JOSEPH_SANDBOX_SCOPE`. See [Running tasks in a sandbox](setup.md#running-tasks-in-a-sandbox). |
| `sandbox.memoryTotal` | `"60%"` | The memory all the sandboxed tasks may hold together, written as `sandbox.memoryMax` is. At the total the system stops the program that holds the most among all the sandboxed tasks, which may be another task's than the one that asked for more, and the tasks carry on. `null` sets no total. It is the `MemoryMax` of `joseph-tasks.slice` in the server user's systemd manager. |
| `editor.enable` | `false` | VS Code in the browser for the workspaces, as `joseph-editor.service`. See [The editor](setup.md#running-the-editor). |
| `editor.package` | `pkgs.openvscode-server` | The openvscode-server package, from the host's nixpkgs. |
| `editor.dataDir` | `/var/lib/joseph/editor` | Where the extensions you install are kept, and in `preferences` your settings, shortcuts, tasks and snippets for every browser. |
| `editor.reconnectionGraceTime` | `900` | Seconds the editor keeps a window's extension processes for a browser that went away without closing it. It does not end a terminal. |
| `editor.extraArgs` | `[ ]` | Further arguments for openvscode-server. |
| `subscriptions.topics` | `[ ]` | The MQTT topic filters a subscription may listen to. Each filter a subscription names must be within one of these. With none, no subscription is used. An empty filter, or one with a comma or a space in it, is refused. See [Notifications from MQTT](using.md#notifications-from-mqtt). |
| `subscriptions.maxRate` | `12` | The most notifications one subscription may send in an hour, or the most tasks it may ask for. A subscription's own `rate` can lower it but not raise it. |
| `subscriptions.totalRate` | `30` | The most notifications all the subscriptions together may send in an hour. |
| `subscriptions.mqtt.url` | `null` | The MQTT broker, as `unix:///path/to/socket` or `mqtt://host:port`. It must be on the same machine (a Unix socket, a loopback address or `localhost`), because the connection is not encrypted. Prefer a Unix socket in a directory only the broker can write: on a loopback port, another local program that takes the port while the broker is down would be sent the password. A user or password in the URL is refused. Unset, the server connects to no broker. |
| `subscriptions.mqtt.username` | `null` | The user the server logs in to the broker as. It is needed when `passwordFile` is set. |
| `subscriptions.mqtt.passwordFile` | `null` | The absolute path, as a string, of a file holding that user's password, such as `"/run/secrets/mqtt-joseph"`. systemd reads it and gives the server a copy as a credential, so the server's user need not be able to read the original. A Nix path (`./password`) or a file in the Nix store is refused, since everything in the store can be read by every user. |
| `subscriptions.mqtt.clientId` | `joseph` | The client ID the server connects with. A second client with the same ID pushes the first off the broker. |
| `environment` | `{ }` | Further environment variables, for the server and for agents. One whose name is the server's own does not reach agents or the editor: see [What agents get of the environment](#what-agents-get-of-the-environment). The others are copied into the tmux server at each start, so tasks started after a change get the new values. |
| `serverOnlyEnvironment` | `[ ]` | Names of further variables in the server's environment that no agent, and not the editor, is to get, such as `[ "SERVICE_API_TOKEN" ]` for a credential that something in the server reads under a name of its own. Sets `JOSEPH_SERVER_ONLY_ENV`. |

The service's `PATH` also takes in the user's own profile, so agents find what the user has installed. Stopping the service leaves agents running in tmux, and the server finds them again when it starts; see [Restarting and updating the service](setup.md#restarting-and-updating-the-service).

Some settings have no option of their own: `JOSEPH_DEFAULT_TIME_ZONE` (see [Time zones](using.md#time-zones)), `JOSEPH_IDLE_WINDOW` (see [Notifications and installing the app](using.md#notifications-and-installing-the-app)), the limits on attachments (see [Attaching files](using.md#attaching-files)), the limits on widgets (see [Widgets](using.md#widgets)), the plan usage settings (see [Plan usage](using.md#plan-usage)) and what the Android app's adb report is checked against (`JOSEPH_TAILNET`, `JOSEPH_PHONE_ADDRESSES`, `JOSEPH_TAILSCALE` and `JOSEPH_ADB`; see [adb to the phone](android.md#adb-to-the-phone)). Set them through `environment`, for example `environment.JOSEPH_UPLOAD_MAX_MB = "50";`.

## Environment variables

The NixOS module sets these from its options. Set them yourself when running a release or a checkout another way.

| Variable | Meaning |
| --- | --- |
| `PHX_SERVER` | Set to serve the web app from a release. |
| `PHX_HOST`, `PORT` | The host name browsers use, and the port. `localhost` and `4000` by default. |
| `JOSEPH_URL` | The address browsers use, when a proxy in front of the web app handles HTTPS. Login links and the addresses of tasks' files are made from it. When it is an `https` address, the session cookie is set for HTTPS alone (`Secure`), so a browser logs in only over HTTPS, or at `localhost`, which browsers treat as secure. A browser that was logged in before gets its cookie again that way on its next page. |
| `JOSEPH_LISTEN_ADDRESS` | The address to listen on. `127.0.0.1` by default. |
| `JOSEPH_ORIGINS` | Further origins allowed to open the app's sockets, separated by commas: `https://joseph.example,http://localhost:4000`. Each is matched exactly, scheme, host and port, and so is the app's own address (`JOSEPH_URL`, or `PHX_HOST` and `PORT`). One written without a scheme or a port takes those of the app's address. A page opened at any other address loads, cannot connect and says so (see [When the page cannot connect](android.md#when-the-page-cannot-connect)). |
| `SECRET_KEY_BASE` | The key that signs browser sessions and agents' tokens. Required in a release. |
| `DATABASE_PATH` | The SQLite database file. Required in a release. |
| `JOSEPH_DEV_DATABASE` | The database of a development server run from a checkout, which reads no `DATABASE_PATH`. `joseph_dev.db` in the checkout by default. |
| `POOL_SIZE` | How many connections to the database a release keeps open. `5` by default. |
| `JOSEPH_SCRATCH_DIR`, `JOSEPH_WORKSPACES_DIR` | Where scratch areas and worktrees are made. |
| `JOSEPH_EDITOR_SOCKET` | The Unix socket of an openvscode-server for the web app to serve under `/vscode`. Unset, there is no editor. See [The editor](setup.md#running-the-editor). |
| `JOSEPH_EDITOR_RESTART_FILE` | A file the server writes when a device is logged out, for whatever runs the editor to watch and restart it. The editor stays shut from the logout until it has restarted. |
| `JOSEPH_EDITOR_RUN_FILE` | A file whose contents differ for each run of the editor, written by whatever starts it, by which the server knows the editor has restarted. Unset, it goes by the socket file, which proves less. |
| `JOSEPH_EDITOR_HOLD_FILE` | Where the server keeps the fact that the editor is shut, so that a restart of the server does not open it. Unset, `editor-hold` in the runtime location. |
| `JOSEPH_EDITOR_PREFERENCES_DIR` | The folder where the server keeps the editor's settings, shortcuts, tasks and snippets, so that every browser has the same. Unset, each browser keeps its own. |
| `JOSEPH_SSH_DESTINATION` | Where the command copied by a workspace's **Open in terminal** button logs in over SSH, as `user@host` or a host alone. The NixOS module sets it from `sshDestination`. Unset, the command names the app's host (`PHX_HOST`, or the host of `JOSEPH_URL`) and SSH logs in as the user's own name. |
| `JOSEPH_GIT_JAIL` | The path of bubblewrap (`bwrap`), in which the server runs its own git commands on local files. The NixOS module sets it. Unset or empty, they run without a sandbox, still with the repository's hooks and filters turned off, and the server logs a warning at start. See [How the server uses git](setup.md#how-the-server-uses-git). |
| `JOSEPH_GIT_HOSTS` | The hosts, separated by commas, that the server's own git may fetch from besides github.com, gitlab.com, codeberg.org and bitbucket.org. The NixOS module sets it from `gitHosts`. |
| `JOSEPH_TASK_SANDBOX` | The path of bubblewrap (`bwrap`) for the sandbox that tasks can run in. Unset or empty, there is none, and a task that the policy says must be sandboxed does not start. See [Running tasks in a sandbox](setup.md#running-tasks-in-a-sandbox). |
| `JOSEPH_SANDBOXES_DIR` | Where the home folder of each sandboxed task is made. |
| `JOSEPH_CLAUDE_LOGIN_DIR` | The folder that holds Claude Code's sign-in. Set, every Claude Code session the server starts gets `CLAUDE_SECURESTORAGE_CONFIG_DIR` with this value. See [Claude Code's sign-in](setup.md#claude-codes-sign-in). |
| `JOSEPH_SANDBOX_CLAUDE_TOKEN_FILE` | The file with the token a sandboxed Claude Code signs in with when there is no sign-in folder. |
| `JOSEPH_CODEX_LOGIN_DIR` | The folder that holds the sign-in sandboxed Codex agents share. See [Codex's sign-in](setup.md#codexs-sign-in). |
| `JOSEPH_SANDBOX_COPILOT_TOKEN_FILE` | The file with the token a sandboxed Copilot signs in with. See [Copilot's token](setup.md#copilots-token). |
| `JOSEPH_SANDBOX_OPENCODE_AUTH_FILE` | The file with the exported sign-in a sandboxed OpenCode imports. See [OpenCode's sign-in](setup.md#opencodes-sign-in). |
| `JOSEPH_SANDBOX_MEMORY_MAX` | The memory one sandboxed task may hold, as systemd writes it (`25%`, `8G`). Unset or empty, there is no limit. With it set, the server's user needs a systemd manager of its own that stays up (`loginctl enable-linger`), or sandboxed tasks do not start. The total for all sandboxed tasks is not a variable: it is the `MemoryMax` of that manager's `joseph-tasks.slice`, which the module sets and which is yours to set without it. |
| `JOSEPH_SANDBOX_SCOPE` | The `systemd-run` program that starts each sandbox under the memory limit. Without it, `systemd-run` on the `PATH`. |
| `JOSEPH_FILES_DIR` | Where each task's files area is made. Agents see their own folder under the same name. |
| `JOSEPH_FILES_URL` | Not one you set: the server gives each agent the address of its own files area under this name, made from `JOSEPH_URL` (or `PHX_HOST` and `PORT`). Behind a proxy, a wrong `JOSEPH_URL` gives agents addresses that browsers cannot open. |
| `JOSEPH_UPLOADS_DIR` | Where the files attached to messages are kept. It must be outside the workspaces, the scratch areas and every repository, or the server refuses to store an attachment. |
| `JOSEPH_UPLOAD_MAX_MB`, `JOSEPH_UPLOAD_MAX_FILES`, `JOSEPH_UPLOAD_TYPES` | The limits on attachments: megabytes in a file (25), files in a message (10) and the extensions taken (any). See [Attaching files](using.md#attaching-files). |
| `JOSEPH_WIDGETS_MAX_COUNT`, `JOSEPH_WIDGETS_MAX_SERIES_MB`, `JOSEPH_WIDGETS_MAX_WIDGET_MB`, `JOSEPH_WIDGETS_MAX_TOTAL_MB` | The limits on widgets: how many (100), megabytes in a series (1), in a widget (8) and in them all (200). A whole number above 0; anything else stops the server at boot with an error that names the variable. See [Widgets](using.md#widgets). |
| `JOSEPH_VAULT_DIR` | The vault. |
| `JOSEPH_DEFAULT_TIME_ZONE` | The IANA name of the zone to make a schedule in when no browser has reported one, such as `America/Toronto`. Without it such a schedule is refused until a zone is known. |
| `JOSEPH_CONFIG_DIR` | The folder that holds `AGENTS.md`. |
| `JOSEPH_RUNTIME_DIR` | Per-session files for harnesses. Nothing in it needs to outlive a reboot. |
| `JOSEPH_MCP_SOCKET` | The Unix socket that the `joseph` command talks to. |
| `JOSEPH_CLI` | The path of the `joseph` command as agents see it. |
| `JOSEPH_REPOS` | Repositories tasks may work on: `name=path:name=path`. |
| `JOSEPH_REPO_MODES` | The git mode of any of those repositories that names one: `name=mode:name=mode`, where a mode is `branch`, `direct` or `mixed`. The server does not start with a mode it does not know or a name `JOSEPH_REPOS` does not list. |
| `JOSEPH_PUSH_CONTACT` | The contact address sent with notifications. |
| `JOSEPH_USAGE` | `0` turns off plan usage: nothing is read and Claude Code agents get no status line command. On by default. |
| `JOSEPH_USAGE_ACTIVE_WITHIN`, `JOSEPH_USAGE_CLAUDE_EVERY`, `JOSEPH_USAGE_CLAUDE_FLOOR`, `JOSEPH_USAGE_CODEX_EVERY`, `JOSEPH_USAGE_CODEX_FLOOR`, `JOSEPH_USAGE_CODEX_IDLE`, `JOSEPH_USAGE_COPILOT_EVERY`, `JOSEPH_USAGE_COPILOT_FLOOR` | How often plan usage is read, in minutes. See [Plan usage](using.md#plan-usage). |
| `JOSEPH_IDLE_WINDOW` | How many seconds a page of the app counts as in use after you last touched it. No notification is pushed while one is. A whole number above 0; anything else stops the server at boot with an error that names the variable. `120` by default. |
| `JOSEPH_TAILNET` | The ranges the tailnet gives addresses from, separated by commas, when they are not Tailscale's own (`100.64.0.0/10,fd7a:115c:a1e0::/48`). An address the Android app reports for adb is taken only inside them. |
| `JOSEPH_PHONE_ADDRESSES` | The phone's own addresses on the tailnet, separated by commas, such as `100.99.0.5`. With it, an address the Android app reports for adb is taken only when it is one of these, and the tailnet is not asked. |
| `JOSEPH_TAILSCALE` | The `tailscale` program the server asks which node is the phone, when it is not the `tailscale` on the `PATH`. |
| `JOSEPH_ADB` | The `adb` program `joseph phone adb-connect` runs, when it is not the `adb` on the `PATH`. Set it for the server, which hands it to the command with the address, since a task's shell is not given the server's variables. The same variable set in the shell the command runs in comes first. |
| `JOSEPH_WHISPER_URL` | The address of `whisper-server`, such as `http://127.0.0.1:8781`. Without it there is no dictation. See [Dictation](dictation.md). |
| `JOSEPH_WHISPER_INTERIM_URL` | The address of the second `whisper-server`, with a small model, for live text while the user speaks. Without it there is no live text. |
| `JOSEPH_DICTATION_INTERIM` | `0` or `false` turns live text off even with `JOSEPH_WHISPER_INTERIM_URL` set. |
| `JOSEPH_DICTATION_INTERIM_EVERY` | Milliseconds of new audio between live passes, at least 200. `1000` by default. |
| `JOSEPH_SPEECH_URL` | The address of `joseph-speech`, which makes the voice that reads replies aloud, such as `http://127.0.0.1:8785`. Without it the server has no voice. See [Reading aloud](setup.md#reading-aloud). |
| `JOSEPH_SPEECH_VOICES` | The names of the voices it has, with commas between them. |
| `JOSEPH_SPEECH_VOICE` | The one that reads until another is chosen in the settings. |
| `JOSEPH_VOICE_URL` | The address of `joseph-voice`, the turn model that judges the end of speech in a dictation that a pause ends, such as `http://127.0.0.1:8784`. Without it no pause is judged. See [The end of speech](dictation.md#the-end-of-speech). |
| `JOSEPH_DICTATION_TURN` | `shadow` (the default) logs the turn model's verdicts and acts on none, `on` acts on them, and `off` asks for none. |
| `JOSEPH_QUICK` | `1` or `true` turns on quick answers at the lock screen: a short request spoken at the locked phone that needs nothing of the user's is answered without an unlock and without Joseph. Off without it. See [Quick answers at the lock screen](dictation.md#quick-answers-at-the-lock-screen). |
| `JOSEPH_QUICK_ANSWERS` | What answers a question of general knowledge there: `local` (the default), the model at `JOSEPH_LLM_URL`, or `anthropic`, Anthropic's API. |
| `JOSEPH_QUICK_MODEL` | The model asked with `anthropic`. `claude-haiku-5-5` by default. |
| `JOSEPH_QUICK_KEY_FILE` | A file holding an Anthropic API key, for `anthropic`. The server reads the file at each request, and the key itself is never in the environment or the log. |
| `JOSEPH_QUICK_PLACE`, `JOSEPH_QUICK_LATITUDE`, `JOSEPH_QUICK_LONGITUDE` | Optional: the place a quick answer gives the weather for when the phone cannot say where it is. Its name as the answer says it, and its coordinates in degrees, all three or none. |
| `JOSEPH_LLM_URL` | The address of the local model's `llama-server`, for dictation's correction pass. |
| `JOSEPH_LLM_RESTART_FILE` | A file the server writes when the local model needs a restart; the module watches it with a systemd path unit. |
| `JOSEPH_WHISPER_RESTART_FILE` | The same for `whisper-server`, written when its text looks like a broken GPU's output. |
| `JOSEPH_DICTATION_CORRECTION` | `off`, `matcher` or `local` (the default): how a dictation is corrected. `local` with no `JOSEPH_LLM_URL` is `off`. |
| `JOSEPH_DICTATION_CLAUDE` | Does nothing: the pass through Claude it was for was never built. |
| `JOSEPH_DICTATION_MAX_SECONDS` | The longest dictation, in seconds. `120` by default. |
| `JOSEPH_SUBSCRIPTION_TOPICS` | The MQTT topic filters a subscription may listen to, separated by commas. |
| `JOSEPH_SUBSCRIPTION_MAX_RATE`, `JOSEPH_SUBSCRIPTION_TOTAL_RATE` | The most notifications one subscription, and all of them together, may send in an hour. 12 and 30 by default. The first is also the most tasks one subscription may ask for in an hour. |
| `JOSEPH_MQTT_URL` | The MQTT broker, `unix:///path` or `mqtt://host:port` on a loopback address or `localhost`. Without it the server connects to no broker. |
| `JOSEPH_MQTT_USERNAME`, `JOSEPH_MQTT_PASSWORD_FILE` | The broker user, and a file holding its password. The password is never logged. |
| `JOSEPH_MQTT_CLIENT_ID` | The client ID the server connects with. `joseph` by default. |
| `JOSEPH_COORDINATOR` | `0` stops Joseph's agent from starting with the server. The variable keeps an earlier name for Joseph. |
| `JOSEPH_CLAUDE_COMMAND` | The Claude Code command. Without it, `claude` on the `PATH`. |
| `JOSEPH_CODEX` | `0` or `false` never offers Codex as a harness. Otherwise it is offered when `codex` is on the `PATH` or `JOSEPH_CODEX_COMMAND` names it. |
| `JOSEPH_CODEX_COMMAND` | The Codex command. |
| `JOSEPH_CODEX_MODELS`, `JOSEPH_CODEX_EFFORTS` | The models and effort levels a Codex session may ask for, separated by commas. Without them, those Codex's catalogue lists. |
| `JOSEPH_CODEX_SANDBOX`, `JOSEPH_CODEX_APPROVAL_POLICY`, `JOSEPH_CODEX_APPROVALS_REVIEWER` | How Codex workers run: `workspace-write`, `on-request` and `auto_review` by default. `default` leaves one to Codex's own configuration. |
| `JOSEPH_COPILOT` | `0` or `false` never offers Copilot as a harness. Otherwise it is offered when `copilot` is on the `PATH` or `JOSEPH_COPILOT_COMMAND` names it. |
| `JOSEPH_COPILOT_COMMAND` | The Copilot CLI command. |
| `JOSEPH_COPILOT_MODELS`, `JOSEPH_COPILOT_EFFORTS` | The models and effort levels a Copilot session may ask for, separated by commas. Without them, those Copilot lists for the account. |
| `JOSEPH_COPILOT_PERMISSIONS` | How Copilot workers run: `allow-tools` (the default), `allow-all` or `ask`. See [GitHub Copilot](harnesses.md#github-copilot). |
| `JOSEPH_COPILOT_BLOCK_FORCE_PUSH` | `0` or `false` lets Copilot workers force push. Refused by default. |
| `JOSEPH_OPENCODE` | `0` or `false` never offers OpenCode as a harness. Otherwise it is offered when `opencode` is on the `PATH` or `JOSEPH_OPENCODE_COMMAND` names it. |
| `JOSEPH_OPENCODE_COMMAND` | The OpenCode command. |
| `JOSEPH_OPENCODE_MODELS`, `JOSEPH_OPENCODE_EFFORTS` | The models (`provider/model`) and effort levels (variants) an OpenCode session may ask for, separated by commas. Without them, those OpenCode lists for the providers it is signed in to. |
| `JOSEPH_OPENCODE_PERMISSIONS` | How OpenCode workers run: `auto` (the default) or `ask`. Any other value is taken as `ask`, and a warning is logged. See [OpenCode](harnesses.md#opencode). |
| `JOSEPH_OPENCODE_BLOCK_FORCE_PUSH` | `0` or `false` lets OpenCode workers force push. Refused by default. |

Without the module, a location left unset is in a folder named `joseph` (`joseph-dev` when the server runs from a checkout). The scratch areas, worktrees, files, uploads and vault are `scratch`, `workspaces`, `files`, `uploads` and `vault` in that folder under `$XDG_DATA_HOME` (`~/.local/share` when unset). The config folder is that folder under `$XDG_CONFIG_HOME` (`~/.config`). The runtime files (`sessions`) and the socket (`mcp.sock`) are in that folder under `$XDG_RUNTIME_DIR`, or under the system's temporary directory when that is unset.

### Compaction of Claude Code sessions

The module sets `CLAUDE_CODE_AUTO_COMPACT_WINDOW` in the service's environment, and the server's tmux server is given the same value each time the service starts, with the rest of the variables agents get (see [What agents get of the environment](#what-agents-get-of-the-environment)), because agents take their environment from tmux, which outlives the service. Joseph's own session and every task started after the switch get it. Sessions already running keep the window they started with.

A `CLAUDE_CODE_AUTO_COMPACT_WINDOW` in `services.joseph.environment` wins over the option. With `claude.autoCompactWindow = null` and no such entry the module sets nothing and removes the variable from the tmux server at the next start, so Claude Code decides.

Outside the module (a release or checkout you run yourself) the server does not set the variable. Export it before starting the server, or the tmux server, if you want it.

To check the threshold in force, run a short session with a debug log and look for `effectiveWindow`, which is the window less 20000 (213000 with the default):

```sh
cd "$(mktemp -d)"
claude -p --model haiku --debug-file debug.log "Reply with just: ok"
grep effectiveWindow debug.log
```

### What agents get of the environment

An agent's shell does not get the server's own variables. The server takes them out when it starts an agent, and out of the environment of git, `gh` and the other programs it runs.

Taken out:

- every variable whose name begins `JOSEPH_`, `PHX_` or `RELEASE_`, which covers every setting in the table above with such a name and everything the release's start script exports about the release, `RELEASE_COOKIE` included;
- `SECRET_KEY_BASE`, `DATABASE_PATH`, `PORT`, `POOL_SIZE` and `DNS_CLUSTER_QUERY`;
- each name in `serverOnlyEnvironment` (`JOSEPH_SERVER_ONLY_ENV`, names split by commas or spaces), and with it, when it is one of git's numbered variables (`GIT_CONFIG_KEY_<n>`, `GIT_CONFIG_VALUE_<n>`), the whole of that setting, while git's other numbered settings are passed on under new numbers;
- `BINDIR`, `ROOTDIR`, `EMU` and `PROGNAME`, which the release's start script exports for its Erlang runtime;
- what systemd gives the unit: `INVOCATION_ID`, `JOURNAL_STREAM`, `LOG_NAMESPACE`, `SYSTEMD_EXEC_PID`, `NOTIFY_SOCKET`, `LISTEN_PID`, `LISTEN_PIDFDID`, `LISTEN_FDS`, `LISTEN_FDNAMES`, `WATCHDOG_PID`, `WATCHDOG_USEC`, `CREDENTIALS_DIRECTORY`, `RUNTIME_DIRECTORY`, `STATE_DIRECTORY`, `CACHE_DIRECTORY`, `LOGS_DIRECTORY`, `CONFIGURATION_DIRECTORY`, `MEMORY_PRESSURE_WATCH`, `MEMORY_PRESSURE_WRITE`, `IO_PRESSURE_WATCH`, `IO_PRESSURE_WRITE`, `CPU_PRESSURE_WATCH`, `CPU_PRESSURE_WRITE`, `FDSTORE`, `PIDFILE`, `MAINPID`, `MAINPIDFDID`, `MANAGERPID`, `MANAGERPIDFDID`, `DEBUG_INVOCATION`, `SERVICE_RESULT`, `EXIT_CODE`, `EXIT_STATUS`, the `MONITOR_*` five (`MONITOR_SERVICE_RESULT`, `MONITOR_EXIT_CODE`, `MONITOR_EXIT_STATUS`, `MONITOR_INVOCATION_ID`, `MONITOR_UNIT`) and the `TRIGGER_*` four (`TRIGGER_UNIT`, `TRIGGER_PATH`, `TRIGGER_TIMER_REALTIME_USEC`, `TRIGGER_TIMER_MONOTONIC_USEC`).

Given back to each agent by name, with its own values: `JOSEPH_MCP_SOCKET`, `JOSEPH_MCP_TOKEN` and, for a task, `JOSEPH_FILES_DIR` and `JOSEPH_FILES_URL`.

Everything else reaches agents as before: `PATH`, `HOME`, the locale, and whatever you set for tasks, such as `DOCKER_HOST`, a toolchain's variables, `CODEX_HOME`, `COPILOT_HOME`, `CLAUDE_CONFIG_DIR`, `GH_TOKEN` or an API key. So a variable meant for tasks must not have a name that begins `JOSEPH_`, `PHX_` or `RELEASE_`, and one meant for the server alone must have such a name or be listed in `serverOnlyEnvironment`.

The editor (`editor.enable`) gets `environment` with the same names taken out, those in `serverOnlyEnvironment` and those a `JOSEPH_SERVER_ONLY_ENV` in `environment` lists among them, so its terminal holds none of them. Its start script sets them, as the server's user; the unit itself holds none, since its first step runs as root. So a value reaches the editor as it is written, with `%%` read as a percent sign: systemd fills a specifier such as `%t` in for the server alone, and the build warns of a value that has one. Nix works that out, so it cannot take account of a `JOSEPH_SERVER_ONLY_ENV` in an `EnvironmentFile`. Such a list does not replace the one Nix made: the service adds the names in `serverOnlyEnvironment` and `environment` back to it when it starts. A name that only the file makes private, while `environment` gives it to the editor, stops the service at its start with an error saying to add the name to `serverOnlyEnvironment`, since the editor's terminal already has it. So name in the option every variable that `environment` sets and agents are not to get.

With `RELEASE_DISTRIBUTION` at `none`, the module's default, the release's cookie is set to `none`: nothing uses it, and Elixir's start script puts it on `erl`'s command line, which every local user can read. The service looks at the value it starts with, from an `EnvironmentFile` too, and with anything but `none` it uses the secret in the state directory's `release_cookie`. When `ERL_AFLAGS`, `ERL_FLAGS`, another `ERL_*FLAGS`, `ELIXIR_ERL_OPTIONS` or `RELEASE_VM_ARGS` is set and `RELEASE_DISTRIBUTION` is `none`, the cookie is a new random one at each start, kept nowhere, because flags for the Erlang runtime can turn distribution on too and the service does not tell harmless ones from the others. Set `RELEASE_DISTRIBUTION` to `sname` or `name` to connect to the node with `joseph remote`. The secret is then on the command line, so any local user who reads it can connect to the node and run code as the server. Turn distribution on only where you trust every local user, or hide other users' processes (`hidepid` on `/proc`).

Agents take their environment from the server's tmux server, which keeps the environment it was started with and outlives the service. So at each start the module copies into it the variables of the service's environment that agents get: the locale, `CLAUDE_CODE_AUTO_COMPACT_WINDOW`, and what `services.joseph.environment` and an `EnvironmentFile` set. The server's own variables above are left out, and so is every name you have made private. As for the server, a value from an `EnvironmentFile` wins over one from Nix. At the same time it removes from tmux every variable it did not copy, except `PATH` and the few tmux and the shell keep for themselves, so a variable that is no longer set, or that you have since made private, is gone from tmux at the next start. The copy is done before the server starts, so the agents it starts then get the new values too. Tasks started after a change get the new values, and tasks already running keep theirs. So when you make a variable private that agents have had, change the secret in it as well. `PATH` is not copied, because tmux gives each new session the `PATH` of the server that starts it. When one of git's numbered variables is private, none of them is copied: each agent's launcher gives the agent the others, numbered again.

This keeps the server's key and settings out of logs and out of a project's own `mix phx.server`, which would otherwise find the live database and port. It is not a wall between tasks and the server: see [What a task can reach](setup.md#what-a-task-can-reach).

## Delegation policy: AGENTS.md

Joseph's policy is `AGENTS.md` in the config folder (`paths.config`, or `JOSEPH_CONFIG_DIR`). Without a file, the starter template in `priv/templates/AGENTS.md` applies. The front matter is enforced by the server and the text below it is guidance for Joseph. An edit to the front matter takes effect on the next task. A file the server cannot read as a policy, or one that names a model or effort its harness does not take, stops new tasks until it is fixed.

```markdown
---
delegation:
  default_harness: claude-code # or codex, copilot or opencode, where installed
  default_model: sonnet    # left out, the harness chooses
  default_effort: medium   # left out, the harness chooses
  reuse: per-workspace     # new | per-workspace | per-topic
  when_busy: queue         # queue | new-session | ask
  max_concurrent: 4
coordinator:               # Joseph's own session
  model: opus
  effort: high
workspaces:
  default: scratch
  scratch_ttl: 7d
  repo_finish: pull-request # pull-request | push | none
  git_mode: mixed          # branch | direct | mixed
limits:                    # messages between tasks; 0 turns one off
  peers_per_task: 4
  peer_reply_wait: 30m
  chain_join_window: 30m
links:
  across_repositories: false
connectors:                # MCP servers whose tools change something elsewhere
  - server: timesheet      # as in the tools' names: mcp__timesheet__create_entry
    label: Timesheet
    read: [whoami, list_entries, get_entry]
---

# How to coordinate

- Never do work yourself; always delegate.

# Which harness, model and effort

- When the user names a model or effort, use it.
- Use haiku at low effort for README and other documentation edits.
- Use opus at max effort for anything that touches the scheduler.
```

Standing rules about which harness, model and effort to use for which kind of work go in the text, in plain language, as in the last section above. Joseph reads the text when it starts, and its instructions list the harnesses, the models and effort levels each takes, and the defaults, so it can apply a rule when it calls `start_task`. A rule is guidance for Joseph's judgement. When Joseph names nothing, the server applies what you chose under **Settings**, and failing that the defaults in the front matter. What you ask for in a message comes before all of these. An edit to the text reaches Joseph the next time it starts, so use **Reset conversation** after changing the rules.

Some habits are built into Joseph's own instructions, so a fresh install and an existing `AGENTS.md` both have them: it names a task by its name in a message (the task ID goes only in the `about` list), and it links to files in a task's files area by file name, never to a folder. The same goes for the rules that spare the plans' allowances: continue a session only for a direct follow-up and otherwise start a new task, keep messages short and prefer small tool results, look at `get_usage` before heavy work and step down one level when a weekly window is ahead of an even pace, keep a retry's model and effort, use `xhigh` and `max` only when asked, and stop reviews after two rounds with fix rounds at `high` at most. Rules in `AGENTS.md` come after these and can say otherwise.

| Setting | Meaning |
| --- | --- |
| `default_model`, `default_effort` | What a task in the default harness is launched with when Joseph names neither. Left out, or set to `default`, the harness chooses. They are not carried over to a task started in another harness. A value chosen under **Settings** in the web app comes before these. |
| `coordinator.harness`, `coordinator.model`, `coordinator.effort` | The same for Joseph's own session. The harness is `default_harness` unless set. A change applies to the next conversation. A model or effort chosen under **Settings** comes before these. |
| `reuse: per-workspace` | A repository and branch, or a named workspace, has one session at a time. More work for it goes to the session already there. |
| `reuse: new` | Every request is its own session. A second one for the same branch waits for the first. |
| `reuse: per-topic` | Enforced as `per-workspace`. Matching by subject is left to Joseph. |
| `when_busy: queue` | Work for a session that is in the middle of a turn is sent to it as a message. Claude Code, Codex, Copilot and OpenCode read it during the turn; the session cannot complete without having been shown it. |
| `when_busy: new-session` | A second session is made, and waits until the first has finished with the workspace. |
| `when_busy: ask` | Nothing is done and Joseph asks you. |
| `max_concurrent` | How many tasks may be in a turn at once. `0` means no limit. Tasks over the limit wait and start by themselves. |
| `workspaces.default` | Where a task works when Joseph does not say: `scratch` or `none`. |
| `workspaces.scratch_ttl` | How long a scratch area is kept after its task has finished: `7d`, `12h`, `30m`. |
| `workspaces.repo_finish` | How a task in a repository has to end: `pull-request` (the default), `push` or `none`. See below. |
| `workspaces.git_mode` | The git mode of a repository that names none in the server's configuration: `branch`, `direct` or `mixed` (the default). See [Git modes](#git-modes). |
| `limits.peers_per_task` | How many tasks one task can be linked to at once, for [messages between tasks](using.md#tasks-that-message-each-other). Default `4`. |
| `limits.chain_hops`, `limits.chain_messages_per_hour`, `limits.identical_messages`, `limits.chain_wall_time` | When a chain of messages between two tasks is paused for Joseph to decide: after `12` hops, `60` messages in an hour, `3` messages in a row from one task with the same words (taken as a loop), or `4h` from its first message. The messages an hour and the identical messages are counted over the two tasks' link as well as over the chain. While a chain is paused, every new message between the two tasks waits for Joseph. |
| `limits.task_messages_per_day` | How many messages one task may send in 24 hours. Default `200`. A send over it is refused and Joseph is told. |
| `limits.task_wall_time` | How long a task may stay open before Joseph is told, once. Default `8h`. Nothing is stopped. |
| `limits.peer_reply_wait` | How long a task waits for a peer's reply before Joseph is told, counted from when the question reached the peer. Default `30m`. `0` means a task does not wait: a turn that ends with no report after a question gets the ordinary reminder. |
| `limits.chain_join_window` | How long a chain of messages takes in a message that is no reply: within it of the link's latest message, a task's next message to the same peer carries that message's chain on, so that starting a new chain does not reset the chain limits. Default `30m`. `0` makes such a message start a new chain. |
| `links.across_repositories` | Whether Joseph may link two tasks that work on different repositories. Default `false`. |
| `connectors` | The MCP servers whose tools change something outside this machine, and which of their tools only read. A Claude Code task asks you before any other call to one. `[]` for none. See [Connectors that ask first](#connectors-that-ask-first). |

The limits are there to catch loops and wasted time. A duration is written `30m`, `12h`, `7d` or `90s`, or as a number of seconds, and `0` turns any limit off. They hold whatever workspaces the tasks are in. A link across repositories lets a task that may push to one project be steered by what a task on another one sends it, so keep it off unless you often ask for work that spans projects. Joseph then links such tasks only when your request spans both.

### Connectors that ask first

A task's agent may have MCP servers of its own besides Joseph's, such as the connectors of the Claude account it is logged in to: a ticket system, a time tracker, a calendar. In Claude Code's `auto` mode a task calls their tools without asking. List such a server under `connectors` and every call to one of its tools that changes something waits for your tap on a [permission request](using.md#permission-requests-for-connectors), which shows the tool, the connector and everything the call would send.

```yaml
connectors:
  - server: timesheet
    label: Timesheet
    read:
      - whoami
      - list_entries
      - get_entry
```

- `server` is the server's name as it stands in its tools' names, between `mcp__` and the next `__`: `timesheet` for `mcp__timesheet__create_entry`, and `claude_ai_Timesheet` for a connector of a Claude account called Timesheet. A task's log shows the full name of each tool it asked for. Letters, digits, `_` and `-` only. Two entries cannot name the same server, and one name cannot be another with `__` and more after it, since a tool's name would not say which of the two it belongs to.
- `label` is what the request calls it. Left out, it is the server's name. No two entries may have the same label.
- `read` lists the tools that only read, by their names without the prefix. They are allowed at once and nobody is asked. Every other tool of the server asks, and so does a tool the server gains later, until you add it here. Names are matched whole, with no patterns, so that a new tool is never let through by a name that happens to fit.
- `source` is seldom needed. The `read` list counts only for the server you mean, so Claude Code also has to say that the server comes from the right place: the Claude account for a `claude_ai_` name, and your own or the machine's configuration for any other. A server of the same name in a repository's `.mcp.json` asks at every call. To give a plugin's or a repository's server a `read` list, write `source: plugin` or `source: project`.

Once the list has an entry, every other connector of the Claude account (a `claude_ai_` name) asks at every call too, reading included, until you list it. So a connector you add or rename on claude.ai asks from the start. Any other MCP server that isn't listed is not asked about: when you rename one, its tools stop asking until the entry has the new name.

Change the list with care, because a running task keeps the check it was started with until its agent is started again. When you add, rename, reconnect or remove a connector, first let the running Claude Code tasks end, then change the connector and the list together, and compare the names in the list with those a new task has.

The check is a hook written into the settings of each Claude Code task when it starts and each time it is resumed, a task from a schedule included. Claude Code runs it before every call to a tool of these servers and waits for it, in every permission mode, and a refusal holds against an allow rule saved in the task's folder and the `bypassPermissions` mode. To hold Claude Code's mods (plugins that hook into the program itself) to your refusals as well, turn on [`claude.guardRefusals`](#nixos-module-options); the server's log has a warning at each launch while nothing does. When the server cannot be asked, because it is restarting or the hook cannot run, the call is refused and the task is told that nobody allowed it. A change to the list reaches a running task at its next resume, and a new task at once.

After each call the server compares what was sent with what you allowed. If they differ, or a call was made that you refused or were never asked about, Joseph tells you which tool it was and the task's log says so. This comes after the call and can't take it back.

Once the list has had an entry, no task's agent is launched while `AGENTS.md` cannot be read as a policy, since the server then does not know which tools have to ask. The same goes for a file that is gone or that no longer says anything about connectors. To have none any more, write `connectors: []`. A new task fails and Joseph is told why. A message to a task whose agent has to be started again waits, the task's page says why, and it goes in once the file is mended. On a server whose policy has never listed a connector, such a message goes in as it always did. Tasks are held in the same way while Claude Code's managed settings on the machine (`/etc/claude-code`) turn off hooks such as this one.

What it covers is the calls of a Claude Code task that Joseph started, and of the subagents that task runs on this machine. An agent that runs somewhere else with the same account, such as a cloud session a task starts, has the connectors and not the hook. It is also no barrier to a task that sets out to get round it, since a task has a shell and with it the account's login.

An entry whose `server` matches no tool is not reported. To check an entry, ask a new task for the names of the tools it has from that server, without calling one, and compare them with the entry. Then test the check with a tool that only reads, such as `whoami`: leave it off the `read` list at first, have the task call it, and see that the request comes and that **Deny** stops it. Put it on the list, and the next call goes through without a request. Don't use a call that changes something as the test, since it does change something if the check isn't there.

There is no way to allow a tool for good from the request. Each call is asked about by itself, and several calls made together arrive one after another. A request nobody answers within a day, or whose task ends first, is refused: the call is not made and the agent is told so.

This covers Claude Code only. A Codex, Copilot or OpenCode task has the MCP servers of that program's own configuration, and nothing here asks before it calls them. It also does not stop an agent that goes round the tool; [What a task can reach](setup.md#what-a-task-can-reach) says what an agent can do as the server's user.

Joseph chooses where each task works:

| Workspace | What the task gets | What happens to it |
| --- | --- | --- |
| `scratch` | An empty directory. | Removed once the task has been archived for the days set under [Archived tasks](using.md#archived-tasks), or once the task has been finished for `scratch_ttl` and is not archived. |
| `repo` | A place to work on a listed repository. On the branch lane it is a git worktree on a branch of its own, at `<paths.workspaces>/<repo>/worktrees/<branch>-<id>`. On the direct lane it is the default branch, in the listed checkout itself. See [Git modes](#git-modes). | A worktree is removed once the task has been archived for those days. One with work that is not committed is kept, and the branch always stays. A new task on the same branch while the worktree is kept works in it. The listed checkout is never removed. |
| `named` | A directory in the vault, under `workspaces/`, with a name such as `research/espresso`. A later task that gives the same name works in the same directory. | Kept. The server never removes it; delete the directory yourself when you are done with it. |
| `none` | Nothing, for a task that only uses tools. Its agent starts in an empty directory. | That directory is removed once the task has been archived for those days. |

A name for a named workspace is one or more parts joined by `/`. Each part begins with a letter or a digit and goes on with letters, digits, `.`, `_` and `-`. One named workspace cannot be inside another. A request for a named workspace that a task is already working in goes to that task, as it does for a repository and branch.

If a task's scratch area turns out to be worth keeping, ask Joseph to keep it. Once the task has finished, and while its area is still there, Joseph can move the area into the vault as a named workspace (`promote_workspace`). That includes an archived task whose area has not been removed yet.

### The sandbox for tasks

Where the server has a sandbox ([Running tasks in a sandbox](setup.md#running-tasks-in-a-sandbox)), the `sandbox` section of the front matter says which tasks run in it. Without the section none does. On such a server the file itself has to be there, with its front matter whole: while it is missing, empty or cut short, or its front matter sets nothing, the server starts no task and pushes for none, where a server without a sandbox would carry on with the starter.

Such a server also stops at anything in the front matter that it does not fully understand, so that a slip never turns the sandbox off without a word: a `sandbox:`, or a key in it, with nothing under it, a top-level section it does not know, a key written twice, a second YAML document, or a name in the `sandbox` section that is not a listed repository. The refusal names what is wrong. Tasks start again once the file is put right. A server without a sandbox reads an empty `sandbox:` or key as one that is not there. A mistake in the section does not stop its tasks: it leaves the whole section out, writes a warning to its log at each start, and Joseph tells you with the task. A section with no mistake counts there too, so a task it puts in the sandbox is refused, and never runs outside it without a word. Take the section out, or set the sandbox up, to have such tasks run.

```yaml
sandbox:
  default: off             # off | on
  workspaces:              # by kind of workspace: repo, scratch, named, none
    scratch: on
  repos:                   # by repository, which comes before the kind
    app: on
    legacy: off
  folders:                 # more folders for a sandboxed task
    all:                   # for every sandboxed task
      - /srv/reference
    app:                   # for tasks on the repository app
      - /srv/fixtures
      - path: /srv/cache/app
        write: true
  no_push:                 # repositories the server pushes nothing for
    - legacy
```

| Setting | Meaning |
| --- | --- |
| `sandbox.default` | Whether a task runs in the sandbox when nothing below says: `off` (the default) or `on`. |
| `sandbox.workspaces.<kind>` | The same for one kind of workspace: `repo`, `scratch`, `named` or `none`. |
| `sandbox.repos.<name>` | The same for one listed repository. It comes before the kind's setting. |
| `sandbox.folders.<name>`, `sandbox.folders.all` | Folders a sandboxed task on that repository, or every sandboxed task, sees besides its own. Each is an absolute path, read-only, or a mapping with `path` and `write: true`. Each is judged by where it really is, with links followed, and that folder is what the task sees at the path you wrote. A folder reached through one that tasks can write to, such as another folder given with `write: true` or a task's workspace, stops the task too. A folder you no longer give with `write: true` still counts until the tasks that were given it are archived. A folder that is missing, that is or holds the home of the server's user or one of the server's own folders (`paths.*`, the database's folder, the folder of Claude Code's or Codex's sign-in, the folder that holds Copilot's token or OpenCode's sign-in), or that is inside the server's runtime folder, files, attachments, configuration, vault, `paths.sandboxes` or a sign-in's folder stops the task from starting. So does any folder a task would be given, its workspace or the folder of its own sign-in included, that holds the file with Claude Code's token, Copilot's token or OpenCode's sign-in, or, where the task can write, a link on the way to one. A folder that is replaced by another while the task starts stops it too. |
| `sandbox.no_push` | Repositories whose sandboxed tasks may not have their branch pushed by the server. Such a task commits and leaves its work on the machine. |

The setting is read when a task is made, and the task keeps the answer: a change applies to tasks started after it. A task that must be sandboxed and cannot be is refused before anything is made for it, and the refusal says why. It never runs outside the sandbox in that case. Joseph's own agent is not sandboxed, as it has no tools but Joseph's.

Everything under `sandbox.folders` is given to the tasks, to read or to change as it says, so name nothing there that holds a key or a login.

## Work on a repository

Two settings govern work on a repository, and they answer different questions:

- The **git mode** says where a task works: on a branch of its own, or directly on the default branch. Each repository has one, set in the server's configuration, and `workspaces.git_mode` in AGENTS.md is only the mode of a repository that names none.
- **`workspaces.repo_finish`** in AGENTS.md says what a task has to do with its work before it may complete: push it and open a pull request, push it, or nothing. It is one rule for every repository.

So the mode chooses the lane, and `repo_finish` chooses how strict the ending is on whichever lane the task is on.

### Git modes

A task works on a repository in one of two ways, called lanes:

- On the branch lane the task gets a git worktree of the listed checkout, on a branch of its own. A new branch is cut from the remote's default branch as it is after a fetch, so a stale checkout does not give a task old files. If the fetch fails, the branch is cut from what the machine last saw of the remote, and `start_task`'s result (`fetch_failed`) and the task's brief say why. The same happens when the server would not fetch at all, for a host that is not in `gitHosts` for example, with the reason in `fetch_refused`. In a repository with no remote the branch is cut from the checkout's current commit. The task ends by pushing its branch and opening a pull request.
- On the direct lane the task works on the repository's default branch itself and ends by pushing to it, with no pull request. One task works there at a time.

Each repository has a git mode that says which lanes are open:

| Mode | What tasks do | Use it for |
| --- | --- | --- |
| `branch` | Every task takes the branch lane. A request for the direct lane is refused and nothing starts. | A repository whose changes should all go through a pull request. |
| `direct` | Every task takes the direct lane. A request for a task branch is refused and nothing starts. | A repository where each piece of work builds on the last and nothing waits for review, such as a log that is added to several times a day. |
| `mixed` | Joseph chooses the lane for each task. A task takes the branch lane when Joseph does not say, since that lane cannot put work on the default branch that nobody has looked at. The same goes for a scheduled task, unless its schedule names a lane. | A repository that gets both kinds of work. |

Set the mode with the repository, in the NixOS configuration:

```nix
services.joseph.repos = {
  shop = "/home/garth/src/shop";   # no mode of its own
  joseph = {
    path = "/home/garth/src/joseph";
    mode = "branch";
  };
  notes = {
    path = "/home/garth/src/notes";
    mode = "direct";
  };
};
```

Without NixOS, list the modes in `JOSEPH_REPO_MODES` beside `JOSEPH_REPOS`. A repository that names no mode has `workspaces.git_mode` from AGENTS.md, and that is `mixed` unless you set it. A repository given as a path alone, which was the only form before there were modes, is therefore `mixed`: set `branch` on any repository that must never be pushed to directly.

Joseph sees each repository's mode (`list_repos`, and its instructions list them when it starts) and each task's lane (`list_tasks` and `get_task`, under `workspace`). You can tell it which lane to use in a message, as in "log this straight to main", or write a rule in the text of AGENTS.md.

### The direct lane

The direct lane works in the listed checkout itself, on its default branch. There is no second clone, and no worktree either: git does not let a worktree check out a branch that the main checkout already has. The repository must have a remote. The server uses the checkout's own remote, `origin` or, when there is no `origin`, the first one, whatever it is called.

Because a task works in your checkout, the server checks it before each task's agent starts, in this order: it must be on the default branch, with nothing that is not committed; then the server fetches, and it must have no commit the remote lacks; then the server fast-forwards the default branch to where the remote has it. It never does anything but fast-forward. If any check fails, the server changes nothing, the task fails before its agent is launched, and Joseph is told what was found and where, so that it can ask you. What is there may be the only copy of your work or of an earlier task's. The same happens when the remote cannot be reached. To put it right, go to the checkout and commit and push, stash or discard what is there, or switch back to the default branch, or have Joseph send a task in a scratch workspace to do it. The next task then starts.

So keep the listed checkout on its default branch and clean if the repository uses the direct lane, and do your own work in a worktree or another clone. The task branches of the branch lane are local branches of the same repository, and each lives in its own worktree under `<paths.workspaces>/<repo>/worktrees/`, so they never get in the direct lane's way.

The default branch is the one the remote names as its default.

Only one session works in the checkout at a time. A second request for the direct lane of the same repository is handled like any request for a busy workspace: `reuse` and `when_busy` decide whether it goes to the session already there as a message, waits as a session of its own, or comes back to you as a question. A session that waited gets its own checks, fetch and fast-forward when it starts.

The task is told to commit on the default branch and push with `git push <remote> <branch>`, and to open no pull request. If the push is rejected because someone else pushed first, it is told to run `git pull --rebase <remote> <branch>`, settle any conflict and push again, and never to force a push. `complete_task` is refused while the checkout has changes that are not committed, or commits that the remote's default branch does not have, as on the branch lane, and the task's `pr_url` stays empty. A commit on the default branch counts as not pushed even when a task branch in the same repository happens to contain it. Once the task has pushed, the checkout is level with the remote, so there is nothing to catch up afterwards.

### How a task in a repository ends

Work that exists only in a task's worktree can be lost, so there is a standing rule for every task in a repository. This section describes it for a task on a branch of its own; the direct lane's version is above. The task commits all of its work on its own branch, pushes the branch to `origin`, and opens a pull request against the repository's default branch, or updates the one the branch already has. It never merges into the default branch or pushes to it. Merging is yours to do, from the pull request.

The server tells each such task the rule when it starts it, so Joseph does not have to write it into a brief, and the server checks the worktree when the task calls `complete_task`:

| The worktree has | What happens |
| --- | --- |
| Nothing new, or everything committed and pushed | The task completes. A task that only read needs no commit, push or pull request. |
| Changes that are not committed, or files git neither tracks nor ignores | The task is not completed. It is told which files, and to commit and push them. |
| Commits that are on no remote | The task is not completed. It is told to push the branch. |
| Commits, in a repository with no remote | The task completes, and its report says that only this machine has the commits. |

A commit counts as not pushed when no remote has it and no other local branch has it either. A branch that holds only what it was made from is therefore clean, even when your own checkout is ahead of the remote. The check fetches nothing: it goes by what the machine last saw of the remote, which a push brings up to date.

A task that really cannot commit or push (the remote refuses it, say) can complete by giving its reason. Its report then begins with what is left in the worktree and why, Joseph is told to put that first in its summary to you, and the session's log has a `Completion refused` entry for each attempt that was turned back.

The pull request's address is kept on the task. The task gives it when it completes. If it gives none and the branch has been pushed, the server asks `gh pr view` for it, as it does before a task fails or is cancelled, which needs `gh` installed and logged in for the user the service runs as; if `gh` is missing or has no answer within ten seconds, the task has no pull request recorded. The address is shown as a link on the task in the dashboard's list and at the top of the task's page, Joseph includes it in its summary, and `list_tasks` and `get_task` return it as `pr_url`.

To change the rule, set `workspaces.repo_finish` in the front matter of AGENTS.md. It applies to tasks started after the edit, and to every completion from then on:

| Value | The task is told to | Completion with work not committed or pushed |
| --- | --- | --- |
| `pull-request` | Commit, push the branch and open a pull request | Refused |
| `push` | Commit and push the branch | Refused |
| `none` | Nothing | Allowed, and named in the report |

With `none`, say in the text of AGENTS.md, or in the conversation, what you want done with a task's branch, and Joseph will put it in the brief. Rules that add to the standing one, such as a naming scheme for branches or who should review, go in the text too. If AGENTS.md cannot be read as a policy, `pull-request` applies, so a slip in the file does not switch the check off.

The values of `repo_finish` are named for the branch lane. On the direct lane, `pull-request` and `push` both mean commit and push to the default branch, and `none` switches the rule and the check off there as well.

Agents open pull requests with `gh`, so it has to be installed and logged in (`gh auth login`, or a `GH_TOKEN` in the service's environment) for the user the service runs as, and that user has to be able to push to `origin`. For a sandboxed task the server opens the pull request, and records it only when its address is on the host in the remote's address. On a GitHub Enterprise server whose web pages have another host name, the pull request is opened, the task is told that it was not recorded, and you have to look it up yourself.

## Pages

| Address | What it is |
| --- | --- |
| `/` | The dashboard: the conversation with Joseph, requests for your decision and the task list. |
| `/sessions/<id>` | One session's page: its terminal, log and files. Joseph's own session has one too. |
| `/?history=1` | Opens the history overlay, every conversation with Joseph with a search, over the dashboard; `/history` leads there too, and `/history/<number>` shows one conversation. |
| `/?schedules=1` | Opens the schedules overlay: every schedule, each opening to show all its settings and its whole prompt, with pause, resume and delete. The clock in the header opens it, or Schedules in the menu on a phone. `/schedules` leads here too, and `?schedule=<id>` opens one schedule. |
| `/usage` | Opens the usage panel over the dashboard (see [Plan usage](using.md#plan-usage)). |
| `/?memory=1` | Opens the memory overlay over the dashboard: what Joseph remembers, for itself and for each repository, to read, edit or delete. The light bulb in the header opens it over any page, and `/memory` leads here. |
| `/?workspaces=1` | Opens the workspaces overlay, the list of every workspace with its size, over the dashboard. Its header button is beside the widgets button. |
| `/?settings=1` | Opens the settings over the dashboard: notifications, the password, harness, model and effort, how much you hear of tasks' progress, after how many days a finished task is archived and how long archived tasks' files are kept, the memory switch, logged-in browsers, and a link to the server status page. The cog in the header opens them over any page, and `/settings` leads here. |
| `/login` | The login page. |
| `/files/<session id>/<file>` | A file a task put out. |
| `/documents/<session id>/<file>` | A Markdown file a task put out, rendered for the document viewer. |
| `/uploads/<id>/<file>` | A file you attached to a message. |
| `/widgets/<id>/images/<name>` | A picture on a widget. |
| `/code/<workspace id>`, `/code/repo/<name>` | Opens a workspace, or a listed repository's checkout, in the editor (see [The editor](setup.md#running-the-editor)). |
| `/vscode/` | The editor itself, passed through to logged-in browsers. |
| `/dashboard/live` | Phoenix LiveDashboard, a look inside the running server (see [Looking inside the server](setup.md#looking-inside-the-server)). |
| `/health` | The health check. Besides it, only the login page and the app's static files, such as its scripts and icons, need no login. |
