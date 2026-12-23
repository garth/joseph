# Running tasks as a different Unix user: a design plan

*Status: proposal of 23 December 2026. Nothing in it is built. It builds on [issue #198](https://github.com/garth/joseph/issues/198), which has the threat model and the first sketch, and it answers both high findings of the security review that followed PR #199: tasks run as the same account as the server, and workers that outlive a restart keep the environment they started with. Section 14 lists the decisions Garth has to make, each with a recommendation.*

## 1. The problem on this host

On joseph the server, every task and Garth's own logins are one account: uid 1000, `garth`. The host sets `services.joseph.user = "garth"`, and tasks run in the tmux server `-L joseph`, which is also garth's. So a task can read everything the server can:

- the key that signs session cookies and every agent's token (`/var/lib/joseph/secret_key_base`) and the release cookie beside it, both kept by the start script;
- the server's environment under `/proc/<pid>/environ`, and the cookie on the release's command line (`-setcookie`);
- the database (every conversation, the login credentials, the push and app keys), the uploads, the vault (memory, schedules, subscriptions, widgets) and the backups;
- every other task's MCP token, in its `launch.sh` before the launcher deletes it, in `mcp.json` and the other harness configs in `/run/joseph/sessions/<id>`, and in each agent's own environment;
- Joseph's own token, terminal and transcript;
- the MCP socket, where the methods that need no token (`joseph/login`, which makes a browser login link, and `joseph/phone_adb`) answer anyone who can connect.

`Joseph.ServerEnv`'s moduledoc says as much: stripping the server's variables removes accidental exposure, and only another user would make it a boundary.

Some of Garth's own files are within reach too, and are worth knowing about whatever is decided here. `~/.secrets` holds the private CA's key (`joseph-tls/ca.key`), which Garth's devices trust, the gateway's TLS key, the MQTT passwords, the Headscale pre-auth key and several API tokens. `/etc/nixos` belongs to garth, so a task can change the host's configuration, which Garth then applies as root.

## 2. What each side needs

Tasks today use, as garth:

- the harness logins: `~/.claude` (with `.credentials.json`), `~/.claude.json`, `~/.codex`, `~/.copilot` and OpenCode's;
- git and `gh` credentials, `~/.ssh` and `~/.gitconfig`;
- rootless Docker (`DOCKER_HOST=unix:///run/user/1000/docker.sock`), which needs garth's lingering user manager;
- adb, through the `adbusers` group;
- mail, calendars and contacts (himalaya, khal, khard, vdirsyncer) and `~/.secrets/icloud-app-password`;
- the development variables the host puts in `services.joseph.environment` (Android, Java, .NET, Prisma, Playwright, `PKG_CONFIG_PATH`, `LIBRARY_PATH`);
- their workspace (a worktree under `/var/lib/joseph/workspaces/<repo>/worktrees`, a direct checkout, scratch or a named workspace in `vault/workspaces`), their files area, their runtime folder and their attachments.

The server itself does all of this to tasks or for them:

- drives their terminals: `new-session`, `load-buffer` and `paste-buffer`, `send-keys`, `capture-pane`, `show-buffer` and control mode (`Joseph.Harness.Tmux`, `Joseph.Terminal`);
- kills an agent's process group (`kill -KILL -- -<pid>`);
- writes each agent's launcher and configs, and reads `status-line.json` back;
- runs git and `gh` in the repositories and worktrees (`Joseph.Workspaces.Git`, `gh pr view`), and git in the Copilot and Codex adapters;
- runs the harnesses' own programs for models and plan usage: `codex app-server`, Copilot's headless mode and catalogue, OpenCode's catalogue and `session export`;
- reads transcripts: `~/.claude/projects/*.jsonl`, Codex's rollouts, Copilot's `events.jsonl`;
- reads Claude Code's `.credentials.json` for the plan's limits (`Joseph.Usage.ClaudeApi`);
- writes trust entries into `~/.claude.json` and Copilot's `config.json`;
- reads the files area and serves it, copies artefacts out of it, measures workspaces with `du` and removes archived ones;
- opens files it does not trust through `Joseph.VerifiedFile.Opener`, whose helpers hold the file on fd 3 while the server opens `/proc/<helper>/fd/3`.

Two facts about the files shape the design. Claude Code writes its transcripts and credentials `0600` in `0700` folders, so no group or ACL can share them. And a POSIX ACL's mask follows the group bits of a file's mode, so a file created `0600`, or chmodded to it, gives every named ACL entry nothing. `Joseph.PrivateFile`, `Paths.private_dir`, the attachments and the MCP listener all chmod to `0600` or `0700` today.

## 3. The options

| Option | Separates the server from tasks | Separates tasks from each other | Keeps tasks' logins and tools | Cost |
| --- | --- | --- | --- | --- |
| A. The server moves to its own user `joseph`, workers stay `garth` | Yes | No | Yes, unchanged | Medium: the crossings in section 5 |
| B. Workers move to a new user, the server stays `garth` | Yes | No | No: every login, Docker, adb, mail and toolchain set up again | High, and Garth's account stays the server's |
| C. A user per task, from a pool | Yes | Yes | No: a login per harness per uid | Very high |
| D. `systemd-run` units with `DynamicUser` | Yes | Yes | No: no home, the uid changes each run and its files are orphaned | High, and needs polkit rules for the server |
| E. Namespaces (bubblewrap) as the same user | Partly | Partly | Yes | Medium, and leaky (below) |
| F. sudo or a setuid helper | A way to cross a boundary, not a boundary | | | Low |

A, B and C are the same idea at different sizes. A is the cheapest because the server needs less than the tasks: a database, a few folders and a socket, and no logins of its own except Joseph's.

D suits stateless jobs. A task here needs a stable home with logins, and Garth's Docker daemon would not serve a dynamic uid.

E can hide `/var/lib/joseph`, `/run/joseph` and other tasks' processes from an agent, and bubblewrap is already on this host. It is not a boundary while the uid is the same: rootless Docker runs outside the sandbox as garth, so `docker run -v /var/lib/joseph:/x` reads everything, and so does `systemd-run --user` or `ssh garth@localhost`. It is worth having as a layer on top of A, for keeping tasks apart (phase 2).

F does not separate anything. It is how A lets the server run a program as the worker, and section 5.2 chooses between sudo and a socket.

## 4. The recommendation

Take option A. The server becomes the system user `joseph`, the module's default, and tasks go on running as garth with everything they use now. The direction of trust is fixed: the server may act as the worker, and the worker must never reach the server's files, processes or sockets except the MCP socket.

Joseph's own agent runs as `joseph`, in a tmux server of its own, with its own Claude Code login. If it ran as garth beside the workers, any task could read its token, its terminal and its transcript, which holds everything the user has said. Garth signs that login in with the same Anthropic account, so the plan's limits that `Joseph.Usage.ClaudeApi` reads from `joseph`'s own `.credentials.json` are the same limits the workers use.

The module gets an `agents.user` option, which defaults to `services.joseph.user`, so nothing changes on a host until it is set. Later phases add per-task isolation (phase 2) and a worker user that is not Garth (phase 3), and the same option carries both.

## 5. Crossing the boundary

### 5.1 Terminals

A new unit, `joseph-agents.service`, runs the workers' tmux server as `agents.user`:

- socket `/run/joseph-agents/tmux.sock`, in a folder made by tmpfiles as `d /run/joseph-agents 2750 garth joseph-agents`, where the group `joseph-agents` has the one member `joseph`. tmux creates its socket group-read-write, and the setgid folder gives it that group;
- a configuration file with `exit-empty off`, so the server stays up with no sessions, and `server-access -a joseph`, which tmux 3.3 and later need before they let another user's client in (the host has 3.8);
- `ProtectProc=invisible`, so agents cannot see the server's processes, their command lines included;
- `restartIfChanged = false`, so that a `nixos-rebuild switch` does not kill every running task;
- its environment from `services.joseph.agents.environment`, declared in Nix. The host's `ExecStartPost` that copies `services.joseph.environment` into tmux's global environment goes.

`Joseph.Harness.Tmux` changes from `-L joseph` to `-S <path>`, with one path for workers and another for Joseph's own agent. With `server-access`, a client running as `joseph` can do everything the server does now: create sessions, paste, send keys, capture and attach in control mode. Commands run inside the tmux server, so they run as garth.

The process-group kill cannot cross as it is: `joseph` cannot signal garth's processes. It goes through the wrapper in 5.2, or `tmux run-shell`, which runs as garth. Later, each agent can run in a `systemd-run --user --scope` of its own, which gives a clean stop and per-task limits.

Joseph's own agent gets its own unit, `joseph-tmux.service` as `joseph`, with its socket in `/run/joseph`. Once no tmux runs inside `joseph.service`, that unit can drop `KillMode=process` and go back to stopping its whole control group.

tmux's client and server must be the same version. Today an upgrade that changes tmux can already leave the server's new client talking to an old tmux server. The agents unit should write the store path of the tmux it started to `/run/joseph-agents/tmux-bin`, and the server should use that binary.

### 5.2 Programs that run as the worker

Some work must happen as garth. Git must, for two reasons: a repository's own configuration can run code (hooks, `core.fsmonitor`, `core.sshCommand`, filters, `diff.external`), so the server must not run git in a worker's repository as itself, and git refuses a repository owned by another user unless `safe.directory` says otherwise. The rest:

- `gh`, and the harnesses' own programs for models, usage and exports, which use garth's logins;
- reads of `0600` files the worker owns: transcripts and `.credentials.json`;
- `du` and the removal of archived workspaces, whose trees may hold read-only folders (Go's module cache, for one) that only their owner can delete;
- killing an agent's process group;
- `Joseph.VerifiedFile.Opener`'s helpers, because `/proc/<helper>/fd/3` cannot be opened across users. They run as garth and stream the bytes back, with the same limits as now. A planted symbolic link in a files area then reaches only what garth could read anyway, where a helper running as `joseph` would reach the database.

Two ways to do it were weighed.

Recommended for phase 1: a sudo rule that lets `joseph` run one program as garth without a password, `joseph-as-worker`, a fixed script in the Nix store. sudo resets the environment and the rule does not allow `SETENV`. The script takes a program from a short allow-list (git, gh, codex, copilot, opencode, du, and its own `read`, `remove-tree` and `kill` verbs), sets the environment from the declared agent environment with garth's `HOME`, changes to the folder it is given and runs the program. `Joseph.Command.run/3` gets an `as: :worker` option that puts the wrapper in front, keeps its time limit and kills sudo on a timeout, which sudo passes on. When `agents.user` is the server's own user the option does nothing, so tests and hosts that have not moved behave as now.

The other way is a socket-activated gate: `joseph-worker-gate.socket` with `Accept=yes`, owned by root and group `joseph`, starting an instance as garth for each connection, which reads a request (program, arguments, folder, input), runs it and sends back its output and exit status. It needs no setuid program, it logs nothing to the journal on every call, and the instance unit can be sandboxed. It does need a small protocol of its own and code on both sides. It is the better long-term choice if sudo's cost or journal noise becomes a problem.

The allow-list is a guard against mistakes and makes an audit easier, but it is no defence against a compromised server: a client with `server-access` to the workers' tmux can already run anything as garth. The rule grants nothing beyond that, and today the server is garth outright. sudo logs every command it runs, so the rule should turn that off for this one program (sudo's `log_allowed`), or the journal fills with git calls.

Polkit with `systemd-run --uid` was rejected as broader than needed, and giving the server `CAP_DAC_READ_SEARCH` as a shortcut was rejected because it would let the server read every file on the host, root's included.

Trust entries stop being written by the server. The launcher, which runs as garth, writes them before it starts the agent, through a `joseph trust` command of the CLI.

### 5.3 The MCP socket and tokens

The socket moves to `/run/joseph-mcp/mcp.sock`, in a folder made as `d /run/joseph-mcp 2750 joseph joseph-mcp`, where the group `joseph-mcp` has the worker users as members. The listener chmods the socket `0660` in place of `0600`. The rest of `/run/joseph` (the editor's restart and hold files, the release's temporary files, Joseph's own runtime folder) stays `0700` and the server's alone. The `joseph` wrapper's `JOSEPH_MCP_SOCKET` follows.

`Joseph.MCP.Listener` checks the caller's uid with `SO_PEERCRED` (`:inet.getopts(socket, [{:raw, 1, 17, 12}])`, which gives the 12-byte `ucred`). Only the server's own uid, root and the worker users may connect at all. `joseph/login` answers only `joseph` and root, so Garth makes a login link with `sudo -u joseph joseph login`, as the module's comment already says for the default account. `joseph/phone_adb` goes on answering the worker users, who use adb.

Tokens are signed with no expiry (`max_age: :infinity`) and carry only the session's id, so a token read once works for as long as the key lasts. Each launch gets a generation, kept on the session and signed into the token. The server refuses a token of an older generation, and the generation moves on whenever the agent is stopped, relaunched or archived.

That still leaves one task able to read another's token, since they share a uid. Phase 2 addresses that. Claude Code's `mcp.json` can take `${JOSEPH_MCP_TOKEN}` from the environment so that the file holds no token, but the environment of a process with the same uid is readable under `/proc`, so this narrows the exposure and does not end it.

## 6. Files and permissions

Server only, owned `joseph:joseph`, `0700` or `0600`:

- `/var/lib/joseph` itself (`0750` from `StateDirectoryMode`, with a named ACL entry `u:garth:--x` so that workers can pass through to the shared folders without listing it);
- `joseph.db` and its `-wal` and `-shm`, `secret_key_base`, `release_cookie` until it goes, `backups`, `uploads`, `rewrite-work`;
- the vault, except `vault/workspaces`;
- `/run/joseph` and Joseph's own runtime folder, tmux socket and home (`/var/lib/joseph/.claude`, `/var/lib/joseph/.claude.json`).

Shared, owned by garth with named ACLs for both users (`u:garth:rwx`, `u:joseph:rwx`, the same as default entries, and nothing for the group or others):

- `/var/lib/joseph/workspaces` with the repositories, their worktrees, scratch and private folders;
- `/var/lib/joseph/scratch`;
- `/var/lib/joseph/files`, with `u:garth:--x` on the folder itself so that a task reaches its own area by name and cannot list the others;
- `vault/workspaces`, the named workspaces;
- the workers' runtime folders, which move to `/run/joseph-agents/sessions/<id>`: the server writes `launch.sh`, `mcp.json` and `settings.json`, and the agent deletes `launch.sh` and writes `status-line.json`;
- a task's attachments. These are copied into its runtime folder, or the task's attachment folder gets the shared ACL; the uploads root and Joseph's own attachments stay the server's.

A default ACL overrides the umask, which is `077` on both sides, so files that tools create with the usual `0666` or `0777` are shared. Files that a tool creates `0600` on purpose are not, and the server reads those through the wrapper. `Joseph.PrivateFile`, `Paths.private_dir` and the attachments' code must use `0660` and `0770` inside the shared folders and leave the privacy to the folder's ACL, because their explicit `0600` and `0700` would set the mask to nothing.

pnpm has put a store at `/var/lib/joseph/.pnpm-store`, where a worker will no longer be able to write. It goes to `/var/lib/joseph/workspaces/.pnpm-store`, on the same file system so that hard links still work, set by `npm_config_store_dir` in the agent environment.

The editor (openvscode-server) keeps running as garth, since it is Garth's editor on the workspaces, under a new `editor.user` option that defaults to `agents.user`. Its data folder moves out of the server's state folder to `/var/lib/joseph-editor`. The server reaches `editor.sock` through a folder in group `joseph-agents`, or an ACL set by root after the start, as the host already does for mosquitto's socket. Its environment becomes `agents.environment` in place of `services.joseph.environment`, which closes the review's medium finding about the editor. A script that runs in the app's origin would then get a shell as garth, where today it gets the server's own user.

The policy file is in `/etc/nixos/config/AGENTS.md`, which is garth's and `0600`, so `joseph` could not read it. In phase 1 the folder gets `u:joseph:r-x` and the file `u:joseph:r--`. Tasks can still change Joseph's policy, and the host's configuration, until phase 3 or until the policy moves to a checkout of its own.

## 7. Harness logins

| Login | Who uses it after phase 1 | Where |
| --- | --- | --- |
| Claude Code for workers | garth | `~/.claude`, as now |
| Claude Code for Joseph's agent | `joseph` | `/var/lib/joseph/.claude`, signed in once by Garth (`sudo -u joseph -H claude`, then `/login`) |
| Codex, Copilot, OpenCode for workers | garth | as now |
| The same harnesses for Joseph's agent | `joseph`, only if Joseph is set to use one | signed in the same way |
| Claude plan usage | the server | `joseph`'s own `.credentials.json`, or garth's through the wrapper if Joseph runs on another harness |
| Codex usage and the catalogues | the server, through the wrapper as garth | garth's homes |
| git, `gh`, SSH, Docker, adb, mail | garth | as now. The server holds none of them |

## 8. The server's secrets

`secret_key_base` is the one that matters. It is created at migration with a new value, since every task so far could read the old one, and it reaches the server by `LoadCredential=` from a root-only file, `/etc/joseph/secret-key-base` or the existing `secretKeyBaseFile` option. `config/runtime.exs` reads it from `$CREDENTIALS_DIRECTORY` and not from the environment, so it never appears in `/proc/<pid>/environ`. Rotating it logs every browser and the Android app out and makes every MCP token invalid, so every worker has to be relaunched (section 10).

The release cookie does nothing while `RELEASE_DISTRIBUTION=none`, but it is still on the command line and on disk. The start script makes a random one at each start and keeps it only in memory.

The MQTT password (`mqtt-joseph-password`) and the TLS files (`joseph-tls/`, read by nginx) move out of `~/.secrets` to root-only files under `/etc/joseph/`, read through `LoadCredential=` as now. This is the one change that helps straight away whatever else is done, because tasks stay garth and keep reading `~/.secrets`. The CA key should leave the machine, or at least garth's home: anyone holding it can make certificates that Garth's devices accept. The Headscale pre-auth key, read by root for `tailscale up`, can move with them. The mosquitto socket's ACL changes from `u:garth:rw` to `u:joseph:rw`.

After phase 1 a task can no longer read the database, the key, the cookie, the server's environment, Joseph's token, terminal and transcript, the vault outside `vault/workspaces`, the uploads it was not given, the backups, or the editor's restart and hold files, and it cannot make a login link. It can still read other tasks' workspaces, files areas, transcripts and tokens, and everything of Garth's.

## 9. Upgrades: workers that survive a restart

The review's second high finding is that a tmux server started by an older release keeps that release's environment, the scrub at boot gives up after an hour, and an agent that is already running keeps what it was started with. The changes:

1. The launcher starts from `env -i` with a declared environment: the agent environment from Nix (in a file whose store path the server is given), `HOME`, `USER`, `PATH`, `TERM` and the locale, then the agent's own variables. Nothing comes from tmux's global environment any longer, so a stale tmux server no longer matters for new launches. This replaces the deny-list in `ServerEnv.strip_script/0` with an allow-list, which the deny-list's moduledoc set aside because the server could not know the names a machine's tasks need. With `agents.environment` in Nix, the operator names them.
2. The workers' tmux server is started by its own unit with a clean environment, so the server's variables never reach it, and no scrub is needed.
3. Each session records the generation it was launched with: a digest of the agent environment and the release's version. After an upgrade the server marks sessions of an older generation, shows "started before the last update" on their card, and relaunches each one at its next safe point (`idle` or `waiting_input`) through the harness's own resume, in the same harness, with a new token generation.
4. When the key changes, every old token is refused at once, so an old agent cannot do anything until it has been relaunched.

The only way to clear what is already in a running process's `/proc/<pid>/environ` is to end that process. Point 3 does that without losing the conversation.

## 10. Migration on the live server

Steps marked *sudo* are Garth's to run. Code and module changes land first, in pull requests, with defaults that change nothing while `agents.user` equals `user`.

1. *sudo* Make `/etc/joseph` (root, `0700`) and move `mqtt-joseph-password`, the `joseph-tls` files and the Headscale key into it. Point the host's nginx, mosquitto and tailscale settings at the new paths. This step stands alone and can be done first.
2. Change `/etc/nixos/joseph.nix`: `user = "joseph"`, `group = "joseph"`, `agents.user = "garth"`, `agents.environment` holding what `environment` holds now, the editor's data folder, mosquitto's ACL to `u:joseph`, `sshDestination` to `garth@joseph`. Its default, `${cfg.user}@${cfg.host}`, would otherwise give the workspaces overlay's terminal button `joseph@joseph`. Change `backup.nix` from `runuser -u garth` to `runuser -u joseph`. Give `joseph` read access to the policy file.
3. Let running tasks reach a stopping point, and note which are open.
4. *sudo* Stop `joseph.service` and `joseph-editor.service`. As garth, end the old tmux server: `tmux -L joseph kill-server`. The agents stop, and their sessions stay to be resumed.
5. *sudo* Snapshot `/var` (btrfs), or copy the database and keys aside.
6. *sudo* Set ownership. The top of the state folder must belong to `joseph` before the unit first starts as `joseph`: when `StateDirectory=`'s owner does not match the unit's user, systemd changes the owner of everything below it, the workspaces included.

   ```sh
   chown joseph:joseph /var/lib/joseph
   chown -R joseph:joseph /var/lib/joseph/{joseph.db,joseph.db-wal,joseph.db-shm,secret_key_base,backups,uploads,vault,rewrite-work}
   chown -R garth:users /var/lib/joseph/vault/workspaces
   setfacl -m u:garth:--x /var/lib/joseph /var/lib/joseph/files
   for d in workspaces scratch files vault/workspaces; do
     setfacl -R -m u:garth:rwX,u:joseph:rwX,d:u:garth:rwx,d:u:joseph:rwx,g::---,o::--- /var/lib/joseph/$d
   done
   setfacl -m u:joseph:rx /etc/nixos/config
   setfacl -m u:joseph:r /etc/nixos/config/AGENTS.md
   ```

   The recursive `setfacl` over the workspaces will take a while, because of `node_modules` and build trees. The editor's data moves to its new folder. The pnpm store moves, or is left to be rebuilt.
7. *sudo* Write a new key into `/etc/joseph/secret-key-base`. The old file goes from the state folder.
8. *sudo* `nixos-rebuild switch`, which makes the users, groups, tmpfiles and sudo rule and starts the units.
9. *sudo* Sign Joseph's agent in: `sudo -u joseph -H claude`, then `/login`.
10. *sudo* `sudo -u joseph joseph login` for a link, and log each device in again.
11. Check: `systemctl show -p User joseph.service` says `joseph`; a test task starts, its terminal shows in the browser, input reaches it, it makes a worktree, commits, pushes and opens a pull request, and finishes; a file in its files area opens; the editor opens and its terminal is garth's; the plan's usage figures appear; an MQTT notification arrives; dictation works. From a task's shell, `cat /var/lib/joseph/joseph.db`, `ls /run/joseph` and `joseph login` must all fail.
12. Resume the tasks noted in step 3. The boot resumer must treat a session whose terminal was on the old socket as gone and resume it in the new tmux server. `Joseph.Sessions.Boot` must be checked for this, and the behaviour added if it is missing.

Rollback, all *sudo*: stop the units, set `user = "garth"` and remove the `agents` settings in `joseph.nix`, `chown -R garth:users /var/lib/joseph` (systemd would also do this itself at the first start, by the rule in step 6), put the key file back in the state folder or keep the new one, and `nixos-rebuild switch`. The database needs nothing undone. If a token generation column has been added by then, an older release ignores it. Keep the new key on rollback: the old one has been readable by every task.

## 11. NixOS changes

In `nix/module.nix`:

- options `agents.user` (default `cfg.user`), `agents.environment` (attribute set, default `{ }`), `editor.user` (default `agents.user`);
- the groups `joseph-agents` (member: the server's user) and `joseph-mcp` (members: the worker users), made only when the users differ;
- `joseph-agents.service` and `joseph-tmux.service` as in 5.1, with tmpfiles rules for `/run/joseph-agents` and `/run/joseph-mcp`;
- in `joseph.service`: `LoadCredential=` for the key, no `release_cookie` file, `KillMode` back to the default once no tmux runs inside it, the new socket path in the CLI wrapper, and the server given the agent environment file's path;
- `security.sudo.extraRules` for `joseph-as-worker`, with logging of allowed commands turned off for it;
- the editor unit: `User = editor.user`, `agents.environment`, a data folder outside the state folder, and access to its socket for the server;
- `sshDestination`'s default from `agents.user`.

On the host (`/etc/nixos`, Garth's): the settings in step 2 of section 10, the secrets in step 1, `backup.nix`, the policy file's ACL and the mosquitto ACL.

A NixOS VM test in the flake (`checks.<system>.worker-user`) with two users, the module and the fake harness should start a task, drive its terminal, run git through the wrapper, read a `0600` transcript and kill the agent, and should check that the worker cannot read the database or make a login link. The host has `/dev/kvm`. CI runs no tests, so it is run by hand before the migration.

## 12. Risks and what breaks

- A place where the server reads or writes a worker's file directly that this plan missed fails with a permission error after the move. The VM test is the main guard. The places listed in section 2 came from a search of `lib/` for `System.cmd`, `Port.open`, `Command.run` and the harness homes.
- A tool's explicit `0600` or `0700`, or a chmod, wipes the ACL's effect on that file. The server copes by falling back to the wrapper. A worker that needs a file the server made `0600` would fail in the same way.
- systemd's recursive chown of the state folder whenever its owner does not match (section 10, step 6).
- A sudo call costs some milliseconds, and the server runs git often. If that shows, the gate of 5.2 replaces sudo.
- Rotating the key logs every device out and invalidates every token: a planned outage of a few minutes, and the phone has to sign in again.
- Garth's habits change: `joseph login` and any `joseph-release eval` are run as `sudo -u joseph`.
- Tasks that used to inspect the live server (its database, `/run/joseph`, its release) can no longer do so. That is the purpose, but the joseph repository's own tasks that relied on it will notice. The journal stays readable to garth through `wheel`.
- Docker, mail, adb and the toolchains do not change, because tasks are still garth.
- Phase 1 does not keep tasks apart from each other, and does nothing for Garth's own account: `~/.secrets`, `~/.ssh` and `/etc/nixos` stay open to tasks.
- tmux versions, as in 5.1.

## 13. Phases

Phase 0, small steps with no new user. Each can ship alone.

1. *sudo* Move the CA key, the gateway key, the MQTT password and the Headscale key out of `~/.secrets` (section 8). This is the smallest useful first step: host changes only, a few minutes, and the most dangerous files are out of tasks' reach at once.
2. The launcher starts from `env -i` with `agents.environment` (section 9, point 1). This fixes most of the upgrade finding for new launches, and the host's `ExecStartPost` into tmux goes.
3. The editor gets `agents.environment`, not `services.joseph.environment`.
4. Token generations, so that a stop or relaunch revokes the token.
5. A release cookie made at each start and never written to disk. The key through `LoadCredential=` and read from a file. While the uid is shared, this keeps the key out of `/proc` environments and logs but not out of reach.

Phase 1, the server becomes `joseph`, in three pull requests and a migration:

- 1a, code: tmux by socket path with two servers, `Command.run/3`'s `as: :worker`, the opener's helpers as the worker, the modes inside shared folders, the listener's socket path, mode and peer check, trust written by the launcher, and the usage readers through the wrapper. Everything behaves as now while the users are the same.
- 1b, module: the options, units, groups, tmpfiles, sudo rule, editor changes and the VM test.
- 1c, the migration of section 10, by Garth.

Phase 2, tasks kept apart: each agent in a `systemd-run --user --scope`, then a bubblewrap sandbox from the launcher with its own PID namespace, showing only the task's workspace, files area, runtime folder and the harness homes it needs. Other tasks' tokens and environments go out of sight. It stays leaky while Docker and the harness homes are shared, so it guards against accidents and casual reading, not against a task that sets out to escape.

Phase 3, a worker user that is not Garth (`joseph-worker`), with its own harness logins (a second sign-in to the same subscriptions), a fine-grained GitHub token for the repositories it works on, an SSH key of its own, its own rootless Docker with linger, `adbusers`, the toolchains through home-manager, and mail only if Garth wants tasks to keep it. Then `~/.secrets`, `~/.ssh`, `/etc/nixos`, Garth's mail and Resilio's folders are out of reach. Because phase 1 already takes `agents.user`, this is mostly host configuration, logins and a chown of the workspaces.

## 14. Decisions for Garth

1. Which user moves. Recommended: the server, to `joseph`. Workers stay garth.
2. Joseph's own agent. Recommended: it runs as `joseph` with its own Claude Code login on the same Anthropic account.
3. How the server runs programs as the worker. Recommended: the sudo rule and wrapper for phase 1, and the socket gate later if sudo's cost or noise shows.
4. Where the shared folders live. Recommended: where they are, with ACLs. Moving them to a folder of their own would be cleaner, but stored workspace paths and the repositories' configured paths would all have to change.
5. Rotating the key at migration, which logs every device out. Recommended: yes, and keep the new key on rollback.
6. `joseph login` only from `joseph` or root, so Garth runs `sudo -u joseph joseph login`. Recommended: yes.
7. `phone_adb` answers the worker users without a token. Recommended: yes, behind the peer check.
8. Agents start from `env -i` with a declared environment, so a variable a task needs must be listed in `agents.environment`. Recommended: yes.
9. Agents started before an update. Recommended: relaunch each one automatically at its next idle or waiting point, through the harness's resume. The alternative is to mark them and leave the relaunch to Garth.
10. Moving the CA key, the gateway key, the MQTT password and the Headscale key out of `~/.secrets` now. Recommended: yes, as the first step, with the CA key kept off the machine if `scripts/joseph-tls.sh` can be run elsewhere.
11. The policy file. Recommended: give `joseph` read access in place and accept that tasks can still change it (and `/etc/nixos`) until phase 3. The alternative is a checkout of its own that only `joseph` can write.
12. `ProtectProc=invisible` on the workers' unit. Recommended: yes.
13. Running tasks at the migration. Recommended: stop them and resume each in the new tmux server, since the new key ends their tokens anyway.
14. Phase 3, a worker user that is not Garth. Recommended: plan it, and decide once phase 1 has run for a while. The main question is which of Garth's logins, mail above all, such a user should have.
