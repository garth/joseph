# Harness adapters

The adapter behaviour and the four adapters: Claude Code, Codex, GitHub Copilot CLI and OpenCode.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

The operator's guide to Codex, Copilot and OpenCode is [harnesses.md](../harnesses.md).

## The behaviour and Claude Code: `Joseph.Harness`

`Joseph.Harness`: the adapter behaviour, and `Joseph.Harness.ClaudeCode`, which runs Claude Code in tmux on the host.
Every adapter starts its agent with `Joseph.Harness.Tmux.launcher/3`, a `launch.sh` that exports the session's environment and runs the command: `Tmux.start/3` takes no environment, so the token is never on tmux's command line or in its session environment.
The launcher is written with `Joseph.PrivateFile` (made 0600 inside a 0700 folder of its own beside the path, so no other user can open it under any umask, then renamed into place, so a link at its name is replaced) and removes itself as it starts; `Tmux.stop/2` kills the agent (`Tmux.kill/1` sends `KILL` to the pane's process group when the hangup does not end it, and answers `:ok` only once tmux has no such session and the group has gone; a harness's `stop/1` passes the answer on) and removes it and the other files named that hold the token (`mcp.json` for Claude Code and Copilot).
Claude Code hooks run `joseph signal` at turn boundaries.
Before typing a message into a turn, the adapter reads the screen (`Joseph.Harness.ClaudeCode.Screen`) and holds the message back unless the empty prompt is showing.
Agents run in Claude Code's `auto` permission mode.
Every agent but Joseph is launched with `--disallowedTools AskUserQuestion,EnterPlanMode,ExitPlanMode` and a `PreToolUse` hook that refuses those tools, so a worker cannot sit at a dialog nobody sees and has to ask through `request_input`.
A `PermissionRequest` hook runs `joseph permission`, which holds any prompt that does appear until `Joseph.Sessions.answer_permission/4` decides it.
An adapter's `status/1` is `:unknown` when the check itself failed (`Tmux.presence/1` tells "no such session" or "no server" from any other failure of `has-session`), and the server never takes that as an agent gone.
Tests use `Joseph.Harness.Fake` (`Fake.exited(:unknown)` for a failed check); tests tagged `:tmux` need tmux installed.
Each run of the tests has a temporary folder and a tmux server of its own, named `joseph-test-<pid>` after the operating system's process (`config/test.exs`), so two runs at once on one machine share no files, and both are removed when the run ends.

## The server's own environment: `Joseph.ServerEnv`

`Joseph.ServerEnv` names the environment variables that are the server's own and keeps them from what the server starts, so that an agent's shell holds none of the server's secrets or settings.
The rule is a deny-list of whole namespaces with an allow-list inside them: `own?/1` is true for a name that begins `JOSEPH_`, `PHX_` or `RELEASE_` and for a fixed list (the secrets `SECRET_KEY_BASE` and `RELEASE_COOKIE`; `DATABASE_PATH`, `PORT`, `POOL_SIZE` and `DNS_CLUSTER_QUERY`; what the release's start script exports for the Erlang runtime, `BINDIR`, `ROOTDIR`, `EMU` and `PROGNAME`; and what systemd gives the unit, such as `INVOCATION_ID`, `JOURNAL_STREAM`, `NOTIFY_SOCKET`, `CREDENTIALS_DIRECTORY`, `STATE_DIRECTORY`, `RUNTIME_DIRECTORY` and the `MEMORY_PRESSURE_*` and `IO_PRESSURE_*` files, with the rest of systemd.exec(5)'s list), and an agent gets back only what its launcher exports by name (`Joseph.Harness.context/2`: `JOSEPH_MCP_SOCKET`, `JOSEPH_MCP_TOKEN` and, for a worker, `JOSEPH_FILES_DIR` and `JOSEPH_FILES_URL`).
Everything else passes: `PATH`, `HOME`, the locale, `DOCKER_HOST` and the toolchain variables an operator puts in `services.joseph.environment`, and what a harness or `gh` logs in with (`CODEX_HOME`, `COPILOT_HOME`, `CLAUDE_CONFIG_DIR`, `GH_TOKEN`, an API key).
A plain allow-list of everything was not taken, because workers are meant to run with their user's tools and logins and the server cannot know the names those need on a given machine; the names it does know are its own, because it reads them, so a setting added later is kept from agents as long as it is named like the others.
`test/joseph/server_env_test.exs` reads `lib/`, `config/` and `nix/module.nix` for every variable named there, and the exports of `nix/package.nix`'s wrapper and of the start script `mix release` writes (`Mix.Tasks.Release.Init.cli_text/0`), and fails on one that is neither the server's own nor in its short list of names shared on purpose.
It cannot see a name built at run time, or one the erts `erl` script exports, which is why `BINDIR`, `ROOTDIR`, `EMU` and `PROGNAME` are listed by hand.
An agent's environment comes from tmux's server, which keeps the environment of whoever started it and outlives the Joseph server, so it is the launcher that counts: `Tmux.launcher/3` begins with `Joseph.ServerEnv.strip_script/0`, shell that unsets the fixed names outright and finds the others in `export -p`, with the shell's builtins alone, before the exports and before the `rm` of the launcher itself, which is a program of its own.
It was run by hand on 2026-12-15 under dash 0.5.13, busybox ash 1.37 and bash (as `sh`, in POSIX mode and not), and the tests run it under `sh`, `dash`, `busybox sh` and `bash`, each skipped with a reason when it is not on the path; NixOS has neither dash nor busybox, and `nix shell nixpkgs#dash nixpkgs#busybox` gives them.
A name of the server's that is not a shell identifier, such as `JOSEPH_A-B`, is out of the launcher's reach: the shells pass it on, `export -p` does not list it, and `unset` refuses it (dash, ash) or leaves it (bash). `child/1` and `Tmux.scrub/1` remove such names, and the server sets none.
`Joseph.ServerEnv.forget_secrets/0`, called first in the application's start, deletes the two secrets from the server's own process environment once the configuration has read them, so nothing the server starts inherits them.
`Tmux.scrub/1` takes the server's variables out of the environment a running tmux server keeps (`set-environment -g -u`), and every tmux command runs with `Joseph.ServerEnv.child/1` as its environment, as does the terminal's control-mode client (`Joseph.ServerEnv.port/1`), so a tmux server started from now on never holds them.
The application runs the scrub in a task of its own after the supervisor starts, each tmux command limited to 5 seconds through `Joseph.Command.run/3`, so a tmux server that does not answer cannot hold up the boot; a failure is logged and tried again after 30 seconds, 2 minutes, 10 minutes and an hour, then left to the launchers.
A stopped tmux server (`kill -STOP`) is how the test checks this: the client dies at the limit, but the server holds the client's stdout, so only `Joseph.Command.run/3`'s bound on the wait for output ends the call.
`Joseph.Command.run/3` runs git, `gh` and the rest the same way, since a repository's git hooks run under them, and `Joseph.Usage.Codex.AppServer` and `Joseph.Harness.Copilot.Headless` start their servers with `Joseph.ServerEnv.port/1`.
tmux copies `SSH_AUTH_SOCK` and the other names in its `update-environment` option from the client at each new session, so an agent has the server's current value of those, not the one tmux started with.
None of this is a boundary: an agent runs as the server's user and can read the server's environment under `/proc`, the database and the key's file, so this removes the accidental exposure (an environment printed into a log, a project's own server started against the live database and port) and nothing more; issue #198 is the proposal to run tasks as another user.

## Codex: `Joseph.Harness.Codex`

### Launch, sandbox and the thread ID

`Joseph.Harness.Codex`: OpenAI's Codex CLI as the harness `codex`, beside Claude Code, for workers and for Joseph.
`config/runtime.exs` registers it when `JOSEPH_CODEX_COMMAND` names the command or `codex` is on the `PATH`, unless `JOSEPH_CODEX=0` (`services.joseph.codex` in `nix/module.nix`); tests register their own harnesses.
It runs Codex's terminal UI in tmux with `--no-daemon` and `--dangerously-bypass-hook-trust`, and passes everything as `-c` overrides (`Joseph.Harness.Codex.Config` writes TOML values): the joseph MCP server with `env_vars` (the token stays off the command line), hooks, `developer_instructions`, and trust for the working directory alone as `projects={"<cwd>" = {...}}`, since Codex splits a `-c` key at every dot and keeps its quotes (`Config.key/1` refuses a part that is not a bare key).
Workers get the `workspace-write` sandbox with network, `--add-dir` for the files folder and the git common dir, approvals `on-request` and `approvals_reviewer = "auto_review"`, unless `config :joseph, Joseph.Harness.Codex` says otherwise (`sandbox`, `approval_policy`, `approvals_reviewer`, from `JOSEPH_CODEX_SANDBOX`, `JOSEPH_CODEX_APPROVAL_POLICY` and `JOSEPH_CODEX_APPROVALS_REVIEWER`, which `services.joseph.codex.sandbox`, `approvalPolicy` and `approvalsReviewer` set; `default` leaves a setting to Codex); Joseph gets `read-only`, `never`, `web_search = "disabled"` and `features.*` off for Codex's own tools.
Codex picks its thread ID, so `start/3` returns `pending-<uuid>` and the optional callback `native_session_id/2` gives the real one from the first hook; the session server records it with a `native_session_recorded` event (`note_native_id`).

### Turn failures, instructions, the transcript and the screen

Turn failures: `PostModelRequest` runs `model-failed.sh` (async) for a failed request, which sends `model_failed` twice; the optional callback `signal/3` (`Joseph.Harness.signal/3`, applied first in the session server's signal handling) makes it `turn_failed` once `Joseph.Harness.Codex.Transcript.turn_outcome/2` finds the turn's `task_complete` with an error, and `:ignore` otherwise.
A worker's instructions pass through the optional callback `worker_instructions/2`: Codex's (`Joseph.Harness.Codex`) adds the reporting rule before and after the shared ones, with the `exec` calls written out (`tools.mcp__joseph__complete_task`), because inside Codex the joseph tools are nested in `exec` and may be left out of its description, and `brief/1` puts the rule after a worker's brief.
The first Codex task on the service answered in its terminal and, once reminded, put an account of the work in `outcome` in place of the result; checked by hand on 2026-12-11 that a worker with these instructions calls `complete_task` unprompted with the answer in `outcome`.
`Joseph.Harness.Codex.Transcript` reads rollouts under `CODEX_HOME/sessions/*/*/*/rollout-*-<id>.jsonl`; `Joseph.Harness.Codex.Screen` reads `capture-pane -e` (`Tmux.capture/2` with `escapes: true`), since the empty prompt shows a faint hint, and `Screen.waiting/1` finds a dialog with numbered answers (trust, sign-in, approval, other), which `screen_waiting/1`, an optional callback that the session server's `check_screen` asks on each `:check_agent`, turns into a `task_blocked` report once two checks in a row have seen it; the fixtures are in `test/support/fixtures/codex/`.
`options/0` takes the models and efforts from Codex's `models_cache.json` (visibility `list`) unless `:models` and `:efforts` are configured (`JOSEPH_CODEX_MODELS`, `JOSEPH_CODEX_EFFORTS`), and always allows a name beginning `gpt-` or `codex-`.
Checked by hand on 2026-12-11 against a dev server with Codex 0.177: a worker completed through the joseph tools, Joseph answered its opening message, and an unknown model came back as `turn_failed`.
Checked by hand on 2026-12-11 that a worker starts with no trust question in each workspace type, and that with the override taken out the question was reported as `task_blocked`.
None of Codex's rollout, hooks or screen is a stable interface, so check these modules when Codex is updated.

## GitHub Copilot: `Joseph.Harness.Copilot`

### Launch and the files it writes

`Joseph.Harness.Copilot`: GitHub Copilot CLI as the harness `copilot`, for workers and for Joseph.
`config/runtime.exs` registers it when `JOSEPH_COPILOT_COMMAND` names the command or `copilot` is on the `PATH`, unless `JOSEPH_COPILOT=0` (`services.joseph.copilot` in `nix/module.nix`).
It runs Copilot's terminal UI in tmux with `--session-id` (the adapter picks the ID, so no provisional one), `--no-auto-update` and `--no-ask-user`, and writes in the runtime folder: `mcp.json` for `--additional-mcp-config`, a plugin (`plugin/.plugin/plugin.json`, `plugin/hooks/hooks.json`) for `--plugin-dir`, since Copilot has no per-session hooks flag, and `instructions/joseph.instructions.md`, read through `COPILOT_CUSTOM_INSTRUCTIONS_DIRS` (Copilot reads only `*.instructions.md` from there).

### Hooks and turn failures

Hooks: `sessionStart`, `userPromptSubmitted` and `agentStop` signal `ready`, `turn_started` and `turn_ended`; `notification` runs `joseph permission copilot`; `errorOccurred` runs `model-failed.sh`, which sends `model_failed` for a failed `model_call` at times over ten minutes (`failed_checks/0`) with the time it ran (`joseph_at`), and `signal/3` makes it `turn_failed` once `Joseph.Harness.Copilot.Transcript.turn_outcome/1` finds a `session.error` ending the turn (Copilot writes no `agentStop` for a failed turn, marks every `errorOccurred` recoverable and retries for half a minute or more).
The hook's time and the error's must both be after the turn began (`turn_started_at`, a virtual field the server sets on the session from `Joseph.Sessions.turn_started_at/1` before each signal; a return to `running` because a permission request was answered or expired is not a new turn, and the answer to the session's own question is), and after the turn before ended in the log (`since`); one without its time is dropped.
While Copilot still retries, `signal/3` returns `:again`, and the server keeps the signal (`recheck`) and passes it again at each `:check_agent` while `status_seq` is unchanged.
The transcript is read backwards from its end (`reverse_lines/2`, which keeps an unfinished line as a list of pieces, so a long line is copied once).

### The permission relay

Copilot's `permissionRequest` hook runs before every tool call, whatever its rules decide, so it is not used.
Instead `joseph permission copilot` turns a `permission_prompt` notification into a permission request with `"screen" => true` (`Joseph.Harness.Permission.copilot_request/1`; the protocol passes `screen` through), and when it is answered the session server calls `Joseph.Harness.answer_prompt/3`, an optional callback.
The relay fails closed: whatever cannot be proved goes to a person at the terminal.
When such a request opens, the server passes it through the optional callback `pin_prompt/2` (`Joseph.Harness.pin_prompt/2`), where Copilot's records a link's target (`realpath -m`) as `tool_input.target`, which the web app shows, pins the request to the one permission request Copilot's log shows it waiting on (`Transcript.pending_permissions/1`, from `permission.requested` and `permission.completed` since the last `session.start` or `session.resume`) as `copilot_request` (for a path prompt only when its `paths` are exactly the notification's path; a shell command's text goes in `tool_input.command`), and marks it `pinned`.
`Copilot.screen_answer/4` decides the key from one capture and the log (`answer_prompt/3` captures twice, 150 ms apart, and types only when both agree): the dialog at the bottom of the screen must be drawn whole (`Screen.dialog/1`: every line between its borders the same width, bordered and padded, every box inside it closed) in a layout Copilot 1.0.108 draws (`Screen.permission/1`: the path prompt, with or without the box of folders a read prompt offers; a shell command; or another dialog with "Yes" first and an Escape "No" last), and the log must show Copilot waiting on exactly one request, this one.
Enter is typed only for a path prompt whose one-line box is exactly the path, or the path, `->` and the pinned target, with the access the log names, while the path still leads where it did (`:target_changed`) and `1. Yes` is the one marked answer; a path that wraps, a prompt for several paths, a shell command and a path or target with whitespace, controls, invisible characters or box lines are never approved.
Escape needs the same log check and only a loose match on the screen.
The fixtures `path_directories.screen` and `command.screen` are built from the dialog code in Copilot's package, not captured.
The session server counts a screen request as answered only once that worked: `{:error, :no_prompt}` (Copilot's own prompt is on the screen) closes it as `permission_expired` with `prompt_gone`; any other error (`:other_dialog`, `:unverifiable`, `:target_changed`, `:not_once`, tmux's) leaves it open.
After a restart the open requests of a session in any status that is not closed are settled: one for the screen is opened again (`from: nil`) unless the agent has gone for certain, and otherwise expires with `harness_exited`.
One that times out is refused on the screen (`screen`: `refused`, `not_found`, `not_refused`, `gone`), and a refusal that fails because the dialog could not be read or with another error is tried again every `:permission_refuse_retry` (30 s) up to ten times unless the agent has gone for certain.

### Permissions and the force-push guard

Workers run as `config :joseph, Joseph.Harness.Copilot, permissions:` says (`JOSEPH_COPILOT_PERMISSIONS`): `allow-tools` (default; `--allow-all-tools --allow-all-urls` and `--add-dir` for the files folder, the folders of the attachments on inputs the agent has (`sent` or `delivered`) and on the one the launch hands over, never one still queued, which `Joseph.Harness.context/2` gives as `attachments` from `Joseph.Attachments.folders_for/2` with `delivering:`, and a linked worktree's own git dir, only when it is directly under the common dir's `worktrees` and its `gitdir` file links back to this checkout's `.git`, never the uploads root or the common git dir), `allow-all` or `ask` (`--allow-tool joseph`).
These are Copilot's path checks, not a sandbox.
In every mode workers are refused a force push unless `:block_force_push` is false (`JOSEPH_COPILOT_BLOCK_FORCE_PUSH`, `services.joseph.copilot.blockForcePush`): `--deny-tool` rules (`shell(git push -f:*)` and so on; Copilot's `:*` rules match only the start of a command, checked by hand), a `preToolUse` hook, `force-push.sh` from `force_push_script/0`, a GNU `grep -E` on the hook's JSON (force flags, `--no-verify`, `core.hooksPath`, `GIT_CONFIG_*`) that must always exit 0 because Copilot refuses the call when `preToolUse` fails, and git hooks in the runtime folder (`git_hook_script/0` under every client hook's name) that git uses through `GIT_CONFIG_COUNT`/`KEY`/`VALUE` in the worker's environment (`git_hooks_env/2`): `pre-push` refuses a non-fast-forward or deleting update (ancestry read with `GIT_NO_REPLACE_OBJECTS=1` and `GIT_GRAFT_FILE=/dev/null`), and any update of an existing remote ref that is not a branch (tags included), then each hook runs the repository's own, found by `git rev-parse --git-path hooks` with only Joseph's own `GIT_CONFIG_*` slot renamed; `git_hooks_env/2` writes out every slot the server's environment has, up to the first gap, before Joseph's.
Joseph gets `--available-tools joseph --allow-all-tools --disable-builtin-mcps`; Copilot's memory cannot be switched off per run.

### Trusted folders

`Joseph.Harness.Copilot.Trust.acquire/4` adds the working directory itself to `trustedFolders` in `COPILOT_HOME/config.json` at launch, unless a person trusted it or a folder above it (a folder above that Joseph added does not count, so a child task gets its own entry), and records it in a ledger beside that file, `joseph-trust.json` (each folder Joseph added and the session IDs holding it, and the folders it released).
`release/3`, from `stop/1`, lets go, and a folder is taken out once no holder needs it (`:alive?`: the session is open in the database or its tmux session lives; the holder asking always counts); a released folder that Copilot writes back from an old copy is taken out again at the next change.
The ledger is written before `config.json` when a folder is added and after it when one is taken out, both with `Joseph.PrivateFile`, keeping `config.json`'s `//` comment lines and other keys, under a `:global` lock per file; `config.json` is replaced only while it is still as it was read and is read back after (three tries), and a ledger with an entry that is not a folder and a list of holders is an error with nothing written.
The workspaces, scratch and named-workspaces roots older versions added are taken out once, and the ledger marks that done only after `config.json` is written.
A configured `:home` is exported as `COPILOT_HOME` to the agent and the headless server.

### The headless server, the catalogue and the transcript

`Joseph.Harness.Copilot.Headless` is a one-shot JSON-RPC client for `copilot --headless --stdio` (Content-Length framing, read incrementally by `feed/2` with limits on a header, a message and the total, the output passing through GNU `dd` (a count in bytes) so that no more than the total and one byte reaches the port, and the server not started without a `dd` that takes `iflag=count_bytes`, and `close/1` draining the mailbox; only the first answer to an id it sent is kept; the server drops requests still running when its input closes, so the port stays open until every answer is in); `Joseph.Harness.Copilot.Catalogue` takes the models and efforts from its `models.list`, cached six hours in `:persistent_term`, with one fetch at a time (`:global.trans` with the caller as requester for a cold miss; the background refresh, `refresh/2`, takes its lock in the task itself and fetches only while the list the caller saw is still the one stored), falling back to the list in `copilot help config` and logging the server's error only masked by `Joseph.Secrets.masked/2` and cut, unless `:models` and `:efforts` are configured (`JOSEPH_COPILOT_MODELS`, `JOSEPH_COPILOT_EFFORTS`).
`options/0` has no `model_pattern`: Copilot carries on with its default model when given one it does not know.
`Joseph.Harness.Copilot.Transcript` reads `COPILOT_HOME/session-state/<id>/events.jsonl` (`user.message`, `assistant.message`, `tool.execution_*`, `session.error`, `session.model_change`, and `permission.requested` and `permission.completed` for `pending_permissions/1`, which reads a log of up to 64 MiB whole).
The screen and log fixtures are in `test/support/fixtures/copilot/`.
Checked by hand on 2026-12-11 against a dev server with Copilot CLI 1.0.108: a worker completed through the joseph tools, a path prompt was relayed and answered from the server, and Joseph on Copilot answered through `notify_user` with no shell.
None of Copilot's hooks, log, screen or headless methods is a stable interface, so check these modules when Copilot is updated.

## OpenCode: `Joseph.Harness.OpenCode`

### Launch and configuration

`Joseph.Harness.OpenCode`: OpenCode (`opencode`, opencode.ai) as the harness `opencode`, for workers and for Joseph.
`config/runtime.exs` registers it when `JOSEPH_OPENCODE_COMMAND` names the command or `opencode` is on the `PATH`, unless `JOSEPH_OPENCODE=0` (`services.joseph.opencode` in `nix/module.nix`).
It runs OpenCode's terminal UI in tmux as `opencode --standalone --session ses_<id>`, with `--auto` for a worker in the `auto` mode and `--prompt` for the brief.
`--standalone` runs a private OpenCode server inside the UI's process, so the session has its own environment (the token in it), plugin and MCP server, and never shares a background OpenCode service a person may run.
The adapter picks the ID (`native_id/1`, `ses_` and the Joseph session's ID), and `--session` both creates and resumes the session, so there is no provisional ID; `resume/3` takes only that ID.
The sessions are kept in OpenCode's usual database, where a person can open one with `opencode --session <id>`.
The configuration is a JSON object in `OPENCODE_CONFIG_CONTENT` (`settings/4`), exported by the 0600 `launch.sh` from `Joseph.Harness.Tmux.launcher/3`, and OpenCode lays it over the user's own, so nothing is written to the user's settings.
It holds the joseph MCP server (`joseph mcp`, with `codemode: false`), the plugin folder, the instructions file, the model as `providerID`, `model` and `variant` (`split_model/1`), the permission rules, `share: disabled` and `update: disable`.
With `codemode` off the joseph tools are plain tools named `joseph_<tool>`, where OpenCode 2.3 would otherwise put an MCP server's tools behind its Code Mode `execute` tool; the tool names in the instructions and the permission rules depend on that.
It writes in the runtime folder: `plugin/index.js` (0600), from `priv/opencode/plugin.js` with the session's constants put in by `plugin_source/1`, and `instructions.md` (0600), which OpenCode adds to the system prompt.
`worker_instructions/2` puts the reporting rule, with the tools' OpenCode names, before and after the shared instructions, and `brief/1` puts it after a worker's brief, as Codex's do.
An effort without a model is not passed on, since OpenCode takes a variant only with its model.

### The plugin

The plugin follows the session's events through `ctx.event.subscribe` and runs `joseph signal`, one signal at a time and in order: `ready` when it loads, `turn_started` at `session.execution.started`, `turn_ended` at `session.execution.succeeded` (with the agent's last text as `last_assistant_message`) and at `session.execution.interrupted`, and `turn_failed` at `session.execution.failed` (with OpenCode's error type and message, which `turn_failure/2` passes on). A signal whose `joseph signal` fails (the server restarting for longer than the command waits, say) is tried again after 2, 10 and 30 seconds and then every 30 seconds until it goes through (`signal_retry` in the constants, which tests shorten), and the signals after it wait for it. None is ever given up, since a lost `turn_ended` would leave the session `running`: while the server cannot be reached the session's stall check (`:stall_after`) is the backstop, and the signals arrive, in order, once it can. Only OpenCode exiting loses them, and then `status/1` finds the agent gone.
`turn_started` is held until the turn's first `session.step.started`, which names the model the turn runs with (the execution starts before it, so a model chosen since the last turn is not known then). It goes out at once if the turn ends or a tool is called before any step, or after `start_wait` (2 s) with the model known so far.
Each signal carries the model (`provider/model`) and variant the turn ran with, which `in_use/2` records; a model run with no variant reports `default`, which is not recorded as an effort.
`native_session_id/2` always gives the adapter's ID, whatever the plugin sends.
Its permission hook, `evaluate`, runs before every tool call and first waits for the signals of the turn so far to reach the server, so a `turn_started` still on its way cannot arrive after a `request_input` in the same turn and take the session out of `waiting_input`. It waits at most `signal_settle` (45 s, about as long as a signal's first tries), so a signal the server will not take does not hold every tool call for ever.
For Joseph it then refuses anything that is not one of its joseph tools (`tools` in the constants, from `Joseph.Harness.OpenCode.tool_names/1`).
For a worker it runs Copilot's `force-push.sh` (`Joseph.Harness.Copilot.force_push_script/0`) on each shell command and refuses one it flags or one it could not check (the script did not end with status 0) and with permissions `ask` it passes each call OpenCode's rules would ask about to `joseph permission` as a request (`tool_name` is OpenCode's action, and `tool_input` the tool's `metadata` with the resources under a name the web app's layouts know, such as `command` for `shell`; see [web-ui.md](web-ui.md#permission-requests-on-screen)) and gives OpenCode the decision, refusing when there is none.
`test/joseph/harness/open_code/plugin_test.exs` runs the plugin under node with `test/support/fixtures/open_code/plugin_driver.mjs` standing in for OpenCode, and is skipped without node.

### Permissions and the force-push guard

Every agent's rules refuse OpenCode's `question` tool, since nobody answers at the terminal.
Workers run as `config :joseph, Joseph.Harness.OpenCode, permissions:` says (`JOSEPH_OPENCODE_PERMISSIONS`, `permissions/1`): `auto` (default; `--auto`, which allows whatever OpenCode's rules do not refuse, and they refuse almost nothing; there is no sandbox and no path check) or `ask` (OpenCode's own rules, with each question relayed by the plugin and answered through the hook, so nothing is typed on the screen).
In both modes workers are refused a force push unless `:block_force_push` is false (`JOSEPH_OPENCODE_BLOCK_FORCE_PUSH`, `block_force_push?/1`, `services.joseph.opencode.blockForcePush`): by the plugin's hook above, and by Copilot's git hooks (`Joseph.Harness.Copilot.git_hook_script/0`) in the runtime folder's `git-hooks`, which git uses through `GIT_CONFIG_*` (`Joseph.Harness.Copilot.git_hooks_env/2`).
As with Copilot, neither is a boundary.
Joseph's rules deny `*` and then allow each joseph tool by name, `joseph_<tool>` for every tool of `Joseph.MCP.Tools.names/1` (OpenCode applies the last rule that matches; a pattern such as `joseph_*` would also match a tool of the user's whose name begins the same way, so a worker's rules name them too), which takes every other tool out of its list except `skill`, whose calls the same rules refuse (checked by hand with OpenCode 2.3.0).
Joseph's agent is launched with `OPENCODE_DISABLE_CLAUDE_CODE=1`, so it reads no `CLAUDE.md` or Claude Code skills.

### Messages and the screen

`send/2` first clears a draft from the composer (`C-u`, up to three times), since OpenCode can put a failed turn's text back there and it would go at the head of the next message, then types the message and presses Enter (`Joseph.Harness.Tmux.submit/3`). While a dialog is on the screen, or the screen cannot be read, it types nothing and answers `{:hold, reason}`: Enter would answer the dialog. The session server takes that from `send/2` as it does from `interject/2`, writing one `input_held` event and trying again at each `:check_agent`.
`interject/2` types a message mid-turn only while the composer is on the screen and empty, and otherwise holds it.
`Joseph.Harness.OpenCode.Screen` reads `capture-pane -e`: the composer is the lines that begin with `┃` above a border of `╹▀▀▀`, the last of them the footer (agent, model and variant, separated by " · "), and only the columns inside the border count, since a sidebar may be drawn beside it. Both are anchored to the screen's real bottom: OpenCode leaves the last row blank, and only that one blank row is passed over. Above it must come the status line, the border and the footer, with the composer's `┃` rows running unbroken up from the footer; or a dialog's last row (the folder) and its buttons ("Allow once"), both with the bar, with the "△ Permission required" title found going up through the same unbroken block of `┃` rows. Text in the conversation that looks like a composer or a dialog, however it is followed, is drawn above these rows and is not taken for either. The stand-in in `open_code_test.exs` draws a fixture down to the pane's bottom row (`put_screen/2`), as OpenCode does.
`Screen.state/1` gives `:prompt`, `:draft` or `:dialog`, and `Screen.waiting/1` reports the "Permission required" dialog as `approval_prompt`, which `screen_waiting/1` passes to the session server's check.
The screen fixtures are in `test/support/fixtures/open_code/`.

### The transcript and the catalogue

`Joseph.Harness.OpenCode.Transcript` reads `opencode session export <id> --standalone`, run through `Joseph.Command.run/3` from `Joseph.Harness.OpenCode.command_dir/0` (a 0700 folder in the runtime location, as OpenCode reads the configuration and plugins of the folder it runs in; `Joseph.Paths.private_dir/1` fails closed unless every folder from `/` down is a real folder, not a link, belonging to the server's user or to root, with none others may write to but a sticky one of root's such as `/tmp`, and the runtime location and the folder itself are the server's user's and 0700; then nothing is run and the reason is logged. `Joseph.Paths.session_dir/2` checks each session's runtime folder the same way, and so do the Codex usage app server's `usage-codex` and the Copilot headless server's `copilot-rpc`) with the adapter's own ID, and maps it to the usual entries: `input`, `said`, `tool_call`, `tool_result`, `turn_ended` and `compacted` (`export.json` is the fixture).
`read_task_log` shows it.
`Joseph.Harness.OpenCode.Catalogue` takes the models from `opencode api GET /api/model --standalone`, run in `command_dir/0` as the export is: those of the providers OpenCode is signed in to, without disabled or deprecated ones, each named `<providerID>/<id>` with its variants as efforts, in the order none, minimal, low, medium, high, xhigh, max and then any others (`Catalogue.efforts/1`). An answer with no `data` list counts as no answer: the empty list is kept for five minutes, not six hours.
The list is kept six hours in `:persistent_term`, refreshed in the background, and asked for again after five minutes when OpenCode does not answer.
The answer holds each provider's settings, keys among them, so `Catalogue.parse/1` reads only the ID, name and variants, and nothing of it is logged.
`options/0` has no `model_pattern`, so `Joseph.Harness.check/3` refuses a model or effort not on the list; `:models` and `:efforts` (`JOSEPH_OPENCODE_MODELS`, `JOSEPH_OPENCODE_EFFORTS`) replace it.
There is no usage source for OpenCode, so the usage panel has no figures for it.

### Tests and what was checked by hand

`test/joseph/harness/open_code_test.exs` (tagged `:tmux`) runs a stand-in for `opencode` in tmux and checks the command line, `OPENCODE_CONFIG_CONTENT`, the environment and the messages; `test/joseph/harness/open_code/` has the tests of the screen, the transcript, the catalogue and the plugin.
Checked by hand on 2026-12-16 against an isolated dev server with OpenCode 2.3.0, with a local fake OpenAI-compatible model and once with `github-copilot/claude-haiku-5.5`: a worker started, reported progress, asked through `request_input`, got its answer and completed through `complete_task`, `read_task_log` showed its transcript, and `start_task` refused an unknown model and an unknown effort.
Joseph on OpenCode was checked only for its tool list (all but `skill` hidden), not run as Joseph.
Not built: usage figures, and an effort without a model.
None of OpenCode's events, plugin interface, export, `/api/model` answer or screen is a stable interface, so check these modules when OpenCode is updated.
