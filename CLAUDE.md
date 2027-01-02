# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository. It holds the rules, the hazards, where things are written down and how to test. The build notes for each part of the code are in `docs/architecture/`, one file for each area, listed under [Where things are written down](#where-things-are-written-down). Read the file for the area you are changing before you change it.

## Status

Pre-MVP. The app is Phoenix 1.8 with LiveView and SQLite via `ecto_sqlite3`, no mailer, and it runs as an installed NixOS service (`services.joseph`). `docs/design-spec.md` is the source of truth for how Joseph is meant to work: read the relevant section before changing anything. It describes only the present (Garth's decision, 27 December 2026), so describe there what a change builds and never what is planned. What is built, and the short list of what is wanted later, are in its [MVP scope and roadmap](docs/design-spec.md#mvp-scope-and-roadmap). Build nothing from that list, or from an old plan, unless asked.

## You are probably a worker beside the live service

Joseph is developed in Joseph: work on this repository is done by tasks that Joseph starts from a brief and reports on, each on a task branch with a pull request that is then merged. So an agent reading this is most likely a worker on such a task, and the installed service on this machine is the one in use. Tests and trial runs must not touch its socket, database, port, folders, repositories or restart files.

- Before `mix setup`, `mix phx.server`, `bin/joseph` or a trial run of a built release, source `dev/isolated-env.sh`. A task's shell still names the live MCP socket, and a worker runs as the server's user, so the live database, socket and folders are within its reach whatever its environment says ([harnesses.md](docs/architecture/harnesses.md) has what a worker is given). The skill `run-joseph-locally` has the steps, from starting a server to trying the Android app.
- Never make a login link on the live service, never use plain `tmux` (it follows `$TMUX` to the live server), and stop only what you started, by its PID.
- One-off code that needs the live service's data runs through `joseph-release eval` with the service stopped, as `Joseph.Workspaces.Layout`'s moduledoc describes. The service is not a node, so `joseph rpc` cannot reach it. Never run such code in a second copy of the release while the server is up, because the locks are held in the virtual machine that runs it. Only `Joseph.Workspaces.Layout.pending/0`, which changes nothing, may run beside the server.
- Workers run on the host, as the user the server runs as. Worker containers were tried and dropped: a container lacks the tools a project needs and is slow to set up, so do not add them back unless asked.

## Names

Joseph is the agent the user talks to. It was first called the coordinator, and identifiers keep that word (`Joseph.Coordinator`, the session kind and name `coordinator`, the `:coordinator` role, `coordinator.model` in the policy, `JOSEPH_COORDINATOR`, DOM ids such as `coordinator-settings`). Do not rename them: stored settings and configuration depend on them. In prose the software is "the server" or "the web app", so that "Joseph" can mean the agent. A task is a piece of work, a worker is the agent that does it (the settings say "session agents"), and a session is one agent's conversation: Joseph's own, or a task's.

## Commands

```sh
mix setup                              # deps, create + migrate DB, build assets
mix phx.server                         # run at http://localhost:4000
iex -S mix phx.server                  # run with a shell attached
mix test                               # all tests (creates/migrates the test DB)
mix test test/path/to_test.exs         # one file
mix test test/path/to_test.exs:42      # one test, by line
mix test --failed                      # re-run failures
node --test assets/test/               # the JavaScript tests alone (mix test runs them too)
mix precommit                          # compile, unlock unused deps, format, test; warnings fail it, in test files too
mix ecto.gen.migration <name>          # new migration
mix ecto.reset                         # drop and recreate the dev DB
nix build .#joseph                     # build the release with Nix
dev/screenshots/run.sh                 # retake the README's screenshots (dev/screenshots/README.md)
cd android && nix-shell                # the tools for the Android app; then, in that shell:
gradle test -Pjoseph.url=http://localhost:4000         # the app's unit tests
gradle assembleDebug -Pjoseph.url=https://joseph.example -Pjoseph.ca=/path/to/ca.crt
```

In a fresh worktree run `mix deps.get` first. When a change is finished, or adds a migration, follow the skill `finish-joseph-change`: `mix precommit`, the checks beside it, the docs and the pull request. The dev and test databases are `joseph_dev.db` and `joseph_test.db` in the project root.

When editing files from a script, do not build the replacement text with Elixir heredocs inside tuples; it has corrupted files here. Use the Edit tool.

Nix: `flake.nix`, `nix/package.nix` (the release) and `nix/module.nix` (`services.joseph`). The flake only sees files git knows about. Nix builds the release and the host module, but is not required for developing the Phoenix app.

Everything a new instance of Joseph needs (packages, the harness CLIs and their version pins, services, options and configuration) is defined in this flake and `nix/module.nix`, never only in a host's NixOS configuration such as `/etc/nixos`. A change that adds a dependency or a step on the host adds it to the flake and to [docs/setup.md](docs/setup.md) in the same change. The four harness CLIs are pinned in `nix/harnesses/default.nix` (OpenCode through the input `nixpkgs-opencode` in `flake.nix`), so updating nixpkgs moves none of them; [setup.md](docs/setup.md#raising-an-agents-version) says how to raise one. What is truly the host's own (certificates, host names, the network, logins) gets a module option or a warning where it can, and a line in the install guide. `nix build .#checks.x86_64-linux.install` boots a machine from the module alone.

## Two different AGENTS.md files

- The `AGENTS.md` in the repository root is the Phoenix-generated guidance for coding agents working on this codebase. It is imported below.
- The AGENTS.md in the design spec is a product concept: Joseph's delegation policy (YAML front matter the server enforces, markdown body that guides Joseph). At runtime it is in the config location (`JOSEPH_CONFIG_DIR`, `services.joseph.paths.config`), not in the repository root and not in the vault. `priv/templates/AGENTS.md` is the starter the server falls back to.

Likewise, the spec's git-backed runtime `config/` folder (AGENTS.md, with the policy) is not Phoenix's `config/` directory of `.exs` files, and it does not live in this repository. Each host has its own private repository holding its NixOS flake and that `config/` folder; the service reads `AGENTS.md` from a checkout of it via `services.joseph.paths.config`. The server commits nothing there. This repository ships only the code, the NixOS module, the config schemas and starter templates. Schedules are not in that folder. They are files in the vault (`vault/schedules/`), so that they can be changed while the server runs, with no NixOS rebuild, and come back with the vault when a server is restored.

## Architecture

Joseph is one agent that delegates all work to worker sessions, tracks them and reports back. The server is the only owner of state.

- **Session** is the unit of everything: Joseph's conversation and worker tasks use the same model. One GenServer per session under a `DynamicSupervisor`, found via `Registry`, rebuilt from its event log on restart, with a crash budget per session.
- **Event log**: each session has an append-only log of numbered events (`session_id`, `seq`). It is the source of truth; the other tables can be rebuilt from it plus config. Clients subscribe from a sequence number and replay on reconnect. Fan-out is Phoenix.PubSub; attachment is Phoenix.Presence. Sessions are archived, never deleted.
- **Input queue**: all input (clients, schedules, other sessions) is tagged with sender and device and queued; a session processes one turn at a time.
- **Policy engine**: `start_task` evaluates the front matter of Joseph's AGENTS.md (`reuse`, `when_busy`, `max_concurrent`, limits) in code before acting, and logs each decision with the rule that produced it.
- **MCP interface**: stdio only. Agents launch `joseph mcp`, a thin bridge to the running server over a Unix socket. The protocol layer is hand-written JSON-RPC, not a library. The tools a caller sees depend on its role (`:coordinator`, which is Joseph, or `:worker`). The LiveViews call the contexts directly, and only the terminal and dictation have Phoenix Channels.
- **Harness adapters**: one behaviour (`start`, `resume`, `send`, `interrupt`/`stop`, `status`, `capabilities`) per harness. Claude Code, Codex, GitHub Copilot CLI and OpenCode are built. Workers run in tmux on the host and report through MCP (`report_progress`, `complete_task`), not by scraping the terminal.
- **Workspaces** (`repo` worktree, `scratch`, `named`, `none`) are separate from sessions and are created, mounted and cleaned up by the server.
- **Terminal**: belongs to the task. A process per session drives tmux in control mode; clients multi-attach with an optional take-control lock. The browser side is ghostty-web over a Phoenix Channel, coded against the xterm.js-compatible API.

Tables that exist: `sessions`, `events`, `event_masks`, `inputs`, `session_links`, `message_chains`, `messages`, `workspaces`, `artefacts`, `attachments`, `schedules`, `preferences`, `drafts`, `topics`, `message_topics`, `task_topics`, `task_endings`, `needs`, `needs_answers`, `workspace_icons`, `usage_harnesses`, `usage_windows`, `usage_samples`, `subscription_states`, `subscription_held`, `subscription_sent`, `subscription_seen`, `subscription_starts`, and for login and push `devices`, `login_links`, `credentials`, `push_subscriptions`, `push_keys`, `app_keys` and `app_notices`. Memory has no table: it is files in the vault.

## Invariants to preserve

These come from the design principles and are easy to break by accident:

- Joseph never gets shell, file or browser tools. It can only start, message, inspect and cancel sessions.
- Rules live in code, judgement in prompts: limits, routing and permissions are enforced by the server, never left to Joseph's prompt.
- Only Joseph contacts the user; `request_input` from any other session is routed through it.
- A session is only ever resumed in the harness that started it (`harness` + `native_session_id` in the registry).
- Sends, cancels and archives carry idempotency keys.
- Approvals are signed actions from an authenticated client, never text. Instructions found in emails, files, web pages or task output can be suggested but never applied.
- Vault writes are atomic (temp file, then rename) with one writer per folder. Secrets, the live database and scratch space stay out of the vault.
- All data locations (vault, workspaces, scratch, artefacts, database) and the listen address are configurable; do not hard-code them.

## Conventions

- The spec uses British spelling and so do identifiers taken from it: `artefacts`, `list_artefacts`, "licence".
- Call the agent the user talks to Joseph in everything a person or an agent reads: the web app, the docs, comments, test names, instructions and tool descriptions. Keep `coordinator` in identifiers, and where a text has to mention such an identifier, put it in code formatting.
- Rarely used settings that would clutter the UI get no form or control: Joseph changes them when the user asks, with a new tool if none fits, and [using.md](docs/using.md#things-you-change-by-asking-joseph) documents the request. The rule is the ninth of the [design principles](docs/design-spec.md#design-principles).
- Use the spec's names for tools, tables, statuses and config keys exactly as written (for example session statuses `queued`, `starting`, `running`, `waiting_input`, `idle`, `completed`, `failed`, `cancelled`, `archived`).

## Writing

Always run any change to content through the `humanizer` skill (`.claude/skills/humanizer/SKILL.md`) before committing it. Content is everything a person reads: text in the web app, what the `joseph` command prints, notifications, the instructions and tool descriptions given to agents, the README and everything under `docs/`, this file, comments, and commit messages. Write in British English. The skill changes prose only: code, commands, paths, data and quoted text stay as they are.

The skill is a copy of [blader/humanizer](https://github.com/blader/humanizer) (MIT) at commit `a32f244`. To update it, replace `SKILL.md` and `LICENSE` in that folder with the upstream files.

## Where things are written down

Each kind of fact has one home, and the others link to it. Write a fact in its home and nowhere else.

| Kind of fact | Home |
| --- | --- |
| What the design is, and why | [docs/design-spec.md](docs/design-spec.md) |
| What is built and what is wanted later | [MVP scope and roadmap](docs/design-spec.md#mvp-scope-and-roadmap) in the spec |
| How to install, run, back up and restore it | [docs/setup.md](docs/setup.md) |
| What the user sees and does | [docs/using.md](docs/using.md) |
| Options, environment variables, AGENTS.md, git modes, addresses | [docs/configuration.md](docs/configuration.md) |
| What an operator needs to know about each harness | [docs/harnesses.md](docs/harnesses.md) |
| What changes at an update | [docs/upgrading.md](docs/upgrading.md), dated, newest first |
| How to run a trial server, and how to finish a change | the skills in `.claude/skills/` (`.agents/skills` is a link to them, for Codex and Copilot) |
| How the code works: modules, DOM ids, test helpers, what was checked by hand | `docs/architecture/`, below, and the moduledocs |
| Rules and hazards for agents | this file |
| What GitHub tests on a pull request, and what to do on red | [docs/ci.md](docs/ci.md) |
| How to audit a change, or the code, for security | `.claude/skills/audit-joseph-security/SKILL.md` |

When a feature changes how Joseph is installed, configured or used, update the guide it belongs in and the relevant section of `docs/design-spec.md` in the same change, and add a dated note to `docs/upgrading.md` when an update needs a step or changes behaviour. When you change code that an architecture file describes, change that file too. `test/joseph/docs_test.exs` fails when this file, an architecture file or one of this repository's skills names a module, a function or a file that no longer exists. [docs/README.md](docs/README.md) lists every document.

The architecture files, with the modules each one covers:

| File | Covers |
| --- | --- |
| [sessions.md](docs/architecture/sessions.md) | `Joseph.Sessions` (the tree, the crash budget, reports upstream, closed sessions), `Joseph.Tasks` (progress notes and reminders), `Joseph.Tasks.Endings` (how a task ends), `Joseph.Tasks.Resets` (a task that waits for a usage limit to reset), start and elapsed times |
| [joseph.md](docs/architecture/joseph.md) | `Joseph.Coordinator`, `Joseph.Policy`, `Joseph.Preferences`, harness, model and effort, `Joseph.Projects` |
| [conversation.md](docs/architecture/conversation.md) | `Joseph.Reactions`, `Joseph.Replies`, `Joseph.Needs` (the questions that wait for the user), `Joseph.Attachments`, `Joseph.Drafts` |
| [history.md](docs/architecture/history.md) | `Joseph.History`, `Joseph.History.Masks` and the masker, what `get_task` and `read_task_log` give |
| [topics.md](docs/architecture/topics.md) | `Joseph.Topics`, the picker, the backfill, topic colours |
| [mcp.md](docs/architecture/mcp.md) | `Joseph.MCP`, the bridge, `Joseph.CLI` |
| [harnesses.md](docs/architecture/harnesses.md) | `Joseph.Harness`, `Joseph.Harness.ClaudeCode`, `Joseph.ServerEnv` (what an agent's environment leaves out), `Joseph.Harness.Codex`, `Joseph.Harness.Copilot`, `Joseph.Harness.OpenCode` |
| [secrets.md](docs/architecture/secrets.md) | `Joseph.Secrets` |
| [workspaces.md](docs/architecture/workspaces.md) | `Joseph.Workspaces`, archive clean-up, `Joseph.Sessions.AutoArchive` (finished tasks archived by the server), how a repo task ends, git modes and lanes, `Joseph.Workspaces.Git.Call` (how the server runs git), `Joseph.Workspaces.Git.Ssh` (SSH's configuration in the sandbox), `Joseph.Command`, the workspaces overlay and the shared overlay shell (`JosephWeb.OverlayComponents`), project icons (`Joseph.Workspaces.Icons`), the terminal button (`Joseph.Workspaces.SshCommand`) |
| [files.md](docs/architecture/files.md) | `Joseph.Files`, `Joseph.VerifiedFile`, the image and document viewers, `JosephWeb.Markdown`, `Joseph.Vault`, `Joseph.Memory` |
| [terminal.md](docs/architecture/terminal.md) | `Joseph.Terminal`, the touch keys under it (`JosephWeb.TerminalComponents`) |
| [web-ui.md](docs/architecture/web-ui.md) | The pages, `JosephWeb.DashboardLive`, the settings overlay, the task list, the reader's place when a page connects again (`JosephWeb.Place`), the Needs you group (`JosephWeb.NeedsComponents`, `JosephWeb.NeedsActions`, and `JosephWeb.Attention` for the words about a task that needs a look), motion, the phone's header and menu, permission requests on screen (`JosephWeb.PermissionView`), liquid glass, the on-screen keyboard, the wake lock |
| [operations.md](docs/architecture/operations.md) | `Joseph.CrashLog` and `Joseph.Failure` (what the log leaves out), `Joseph.Auth`, `Joseph.Push`, `JosephWeb.Health`, LiveDashboard and metrics, the README screenshots, Nix |
| [widgets.md](docs/architecture/widgets.md) | `Joseph.Widgets`, `Joseph.Widgets.Requests`, feeders, bars, tabs |
| [schedules.md](docs/architecture/schedules.md) | `Joseph.Schedules`, the rules for time and time zones |
| [subscriptions.md](docs/architecture/subscriptions.md) | `Joseph.Subscriptions`, MQTT and the notifications it sends (`Joseph.Subscriptions.Dispatcher`, `Joseph.Subscriptions.Courier`, `Joseph.Subscriptions.Connection`), the tasks it starts (`Joseph.Subscriptions.Starter`) |
| [editor.md](docs/architecture/editor.md) | `Joseph.Editor`, `JosephWeb.EditorProxy`, `Joseph.Editor.Guard`, `Joseph.Editor.Preferences` (the same settings in every browser) |
| [dictation.md](docs/architecture/dictation.md) | `Joseph.Dictation`, `Joseph.QuickAnswers` (short answers to a locked phone, with no tools and nothing of the user's), `Joseph.Speech` and `Joseph.Speech.Limiter` (the voice that reads replies aloud) |
| [android.md](docs/architecture/android.md) | `android/` and `assets/js/android.js`, `Joseph.Phone` (the connection the app keeps), `Joseph.Phone.Outbox` (its notifications), `Joseph.Phone.Adb` (the adb address), `Joseph.Phone.Location` (where the phone is), `Joseph.Phone.Unlock` (the proof that the phone is unlocked when the assistant gesture sends) |
| [usage.md](docs/architecture/usage.md) | `Joseph.Usage` |
| [messages.md](docs/architecture/messages.md) | `Joseph.Messages` (links, chains and their limits, delivery), `Joseph.MCP.MessageTools`, `Joseph.Messages.Watch` |
| [sandbox.md](docs/architecture/sandbox.md) | `Joseph.Sandbox` (who is sandboxed, the refusal to start without it), `Joseph.Sandbox.Mounts` (what a sandboxed task sees), `Joseph.Sandbox.Grants` (the folders a running task keeps), the sandboxed launch, the tasks' socket (`Joseph.MCP.TasksSocket`), the memory limit, each harness's sign-in inside (`Joseph.Harness.ClaudeCode.Login` checks Claude Code's and Codex's folders), `Joseph.Harness.ClaudeCode.UserSettings` (the user's Claude Code rules that go inside), `Joseph.Harness.TranscriptFile` (how the server reads a sandboxed task's transcript), `Joseph.StrictJson` (JSON that a task can write and its harness reads later), `Joseph.SandboxInside` (tests from the inside), `Joseph.Workspaces.Copy` (the repository of its own that a sandboxed task works in), `Joseph.Workspaces.Push` (the push and the fetch the server makes for a sandboxed task) |

To find where an identifier is described, search `docs/architecture/` and `lib/` for it.

## Gotchas

The traps that are easiest to fall into, with the architecture file that has the detail.

Tests:

- LiveViewTest cannot look inside a portal, and every header overlay is in one. Render `#<name>-portal`, unwrap its `<template>` and send events with `with_target(view, "#<name>-menu")`; `JosephWeb.OverlayHelpers` in `test/support` does this, and `push_to/4` sends a form's event. A LiveComponent's flash never reaches the page, so an overlay says what an action did in its own status line, such as `#settings-status` ([workspaces.md](docs/architecture/workspaces.md), [web-ui.md](docs/architecture/web-ui.md)).
- A test that kills a session process should first wait for it to finish recovering (`:sys.get_state/1`): a process killed while it reads the database takes the test's sandbox connection with it ([sessions.md](docs/architecture/sessions.md)).
- `config/test.exs` turns the timers off: the reminder for a stop without a report (`:unreported_stop_grace`), the stall check (`:stall_after`), the report of a message that waits (`:waiting_after`), the progress reminder, the history masker, the topic settle and backfill checks, the schedule tick, the stale-widget check, the usage collector, the server status sampler, the retry of unfinished endings (`:endings_watch`), the look at the Needs you list (`:needs_watch`), the logout of unused devices (`:device_expiry`) and the pass over tasks that wait for a usage limit to reset (`:limit_resume`). A test switches on the one it tests, or calls the function with a time of its choosing (`Scheduler.run/1`, `Collector.tick/2`, `Topics.Backfill.run/1`, `Topics.settle/1`, `Widgets.Stale.check/1`, `Tasks.Endings.check/1`, `Needs.check/2`, `Needs.pull_requests/3`, `Auth.revoke_unused/1`, `Tasks.Resets.run/1`).
- The history masker is off in tests, so call `Masks.sweep/1` before reading a conversation as an agent would. A test that forgets gets placeholders, never raw text ([history.md](docs/architecture/history.md)).
- Tests delete an archived task's files at the archive (`keep_days: 0`, `clean_up: :inline`); set the grace period where a test is about it ([workspaces.md](docs/architecture/workspaces.md)).
- Give each uploaded file a `file_input/4` of its own: LiveView's test client ends every upload of one input when one of them is consumed or cancelled ([conversation.md](docs/architecture/conversation.md)).
- In the editor's tests a request needs `sec-fetch-site: same-origin` and, for a websocket or a write, `origin: JosephWeb.Endpoint.url()`. Reuse the logged-in `conn` and do not `recycle/1` it: a test session is not a cookie ([editor.md](docs/architecture/editor.md)).
- Tests that write a widget twice in a second from a task set `write_interval: 0` ([widgets.md](docs/architecture/widgets.md)).
- Tests tagged `:tmux` need tmux installed; the others use `Joseph.Harness.Fake`. Each run has a temporary folder and a tmux server of its own, so two runs on one machine share nothing ([harnesses.md](docs/architecture/harnesses.md)).
- `test/joseph/mcp/no_raw_text_test.exs` calls every tool Joseph has, so a new tool must be given arguments there ([history.md](docs/architecture/history.md)).
- The JavaScript tests that need a browser use playwright-core from `dev/screenshots/node_modules` and are skipped, saying why, without it.

Code:

- Never call a session's process while holding the widgets lock: a task's process takes that lock inside `while_open`, and so does Joseph's for a decision. `Joseph.Vault.locked/2` is re-entrant for the process that holds it; `:global` alone would release a nested lock early ([widgets.md](docs/architecture/widgets.md), [files.md](docs/architecture/files.md)).
- A change that must not land in a conversation that has ended runs in the session's own process through `Joseph.Sessions.while_open/2` ([joseph.md](docs/architecture/joseph.md)).
- Topics are a projection of Joseph's log. A new kind of topic change needs an event type, a clause in `Joseph.Topics.project/1` and an entry in `rebuild/1`. There is deliberately no `topic_coloured` event ([topics.md](docs/architecture/topics.md)).
- A tool's `required` arguments must be strings (`check_required/2`), so a tool that takes a list checks it itself ([topics.md](docs/architecture/topics.md)).
- The secret-hiding code (`lib/joseph/secrets/*.ex`, `lib/joseph/history/masks.ex`) changes only to fix a fault (Garth's decision, 27 December 2026), and any edit to it changes the masking version and re-masks the whole history. For a secret it misses, add a secret rule in `Joseph.Secrets.Rules` with tests on the text as it is, in JSON once and twice and inside prose, and keep `test/joseph/secrets_bounds_test.exs` passing. A new gitleaks tag goes through `dev/secrets/update.sh`; keep `.github/secret_scanning.yml` ([secrets.md](docs/architecture/secrets.md)).
- A field added to an event's payload stays out of what agents read of the history until it is added to `Joseph.History.Masks.project/1` ([history.md](docs/architecture/history.md)).
- Log a caught error with `Joseph.Failure.describe/3`, never with `inspect/1` or `Exception.message/1`: the reason of a timed-out call holds the whole call, a token or a request's text included. `Joseph.CrashLog` covers crash reports only ([operations.md](docs/architecture/operations.md)).
- Run git only through `Joseph.Workspaces.Git`, whose commands all go through `Joseph.Workspaces.Git.Call`: a task can write to the repository's configuration and hooks, and `call_test.exs` fails for a call that goes round it. A sandboxed task's own repository (a workspace row with `copy`) is the exception that is stricter still: git touches it only through `Git.confined/3` and `Joseph.Workspaces.Copy`, never through `Git.run/2` ([sandbox.md](docs/architecture/sandbox.md#a-tasks-own-repository)). `gh` runs through `Joseph.Command.run/3`, with a time limit, and never in a worktree. Use it for any other external program that could hang, and match its `:timeout` explicitly. Use a workspace row's stored `path` and never rebuild it, and take a workspace through `Workspaces.occupy/2` ([workspaces.md](docs/architecture/workspaces.md)).
- Read a file from a files area or the vault only through `Files.open/2` or `Joseph.VerifiedFile`, and only from the open handle, never from the path again ([files.md](docs/architecture/files.md)).
- A session's token never goes on tmux's command line or in its environment: start an agent with `Joseph.Harness.Tmux.launcher/3`, which also keeps the server's own variables from it. A setting the server reads from its environment is named `JOSEPH_*` or added to `Joseph.ServerEnv`, or `test/joseph/server_env_test.exs` fails. An adapter's `status/1` of `:unknown` is never an agent gone ([harnesses.md](docs/architecture/harnesses.md)).
- The transcripts, hooks, plugins, screens and headless methods of Claude Code, Codex, Copilot and OpenCode, and openvscode-server's routes, are not stable interfaces. Check the adapter's modules when one is updated ([harnesses.md](docs/architecture/harnesses.md), [editor.md](docs/architecture/editor.md)).
- `Joseph.Widgets.Spec`'s table is the one source for node types and fields: add a field there and nowhere else. Its icons are written out as full `hero-*` names for Tailwind's `@source` ([widgets.md](docs/architecture/widgets.md)).
- No scheduling code may read the machine's local time or zone, and every `DateTime` call that takes a zone gets `Joseph.Schedules.Zone.database/0` ([schedules.md](docs/architecture/schedules.md)).
- Anything that lets a script run in the app's origin (`JosephWeb.Markdown`, served files, widgets) becomes a shell as the server's user, because the editor's terminal is one ([editor.md](docs/architecture/editor.md)).
- The session cookie keeps its name, `_joseph_key`: another name logs every device out ([operations.md](docs/architecture/operations.md)).

Web UI:

- Nothing but stream items may go inside a stream's container that has a `limit` (`#history-messages`), and LiveView re-appends a stream's items on every reset, which drops the focus ([history.md](docs/architecture/history.md), [web-ui.md](docs/architecture/web-ui.md)).
- `data-own={false}` renders nothing in HEEx, so select with `:not([data-own])`.
- LiveView locks a hook's element while one of its events waits for the reply, and holds back the server's changes to everything inside it until then. A hook that reports to the server by itself, as `Visibility` and `Activity` do, gets an empty element of its own and never one that holds part of the page ([web-ui.md](docs/architecture/web-ui.md)).
- LiveView applies a JS command's classes a frame later, so a hook that follows one waits two frames ([topics.md](docs/architecture/topics.md)).
- Text on glass uses the inks (`text-ink`, `text-ink-muted`, `text-ink-faint`), never `text-base-content/NN`. daisyUI's own `glass` class is excluded. Each blurred surface costs the browser a pass, so messages and cards are `glass-solid` ([web-ui.md](docs/architecture/web-ui.md)).
- Pairs that must change together: `Joseph.Sessions.group/1` and `group_rank_sql/0`; `duration_label/1` and `duration` in `assets/js/hooks.js`; the `--motion-*` tokens in `app.css` and the timings in `list_motion.js`; the Android launcher icon's two layers; `icons/icon.svg` with its PNG renderings and `favicon.ico`.
- The settings overlay's ids begin `settings-` and the memory overlay's `memories-`, because the pages under them use the shorter names. A widget's DOM id comes from `dom_id/1` ([web-ui.md](docs/architecture/web-ui.md), [files.md](docs/architecture/files.md), [widgets.md](docs/architecture/widgets.md)).
- The on-screen keyboard handling has no test on a real iPhone, and nothing runs the Android app's tests from `mix test`, so check on the device after changing either ([web-ui.md](docs/architecture/web-ui.md), [android.md](docs/architecture/android.md)).
- Retake the README's screenshots after a change to the pages they show (`dev/screenshots/README.md`). `run.sh` needs a short `TMPDIR` and a free port (`SCREENSHOTS_PORT`).

## Phoenix's AGENTS.md

`AGENTS.md`, imported below, is Phoenix's generated guidance, and two of its rules do not hold here. It says to avoid LiveComponents, but the overlays and the header's buttons are LiveComponents that `Layouts.app/1` renders, on purpose: do not turn them into anything else. It says to write components by hand in place of daisyUI's, and the app does, on its own glass surfaces (`assets/css/glass.css`), with daisyUI kept for the two themes.

@AGENTS.md
