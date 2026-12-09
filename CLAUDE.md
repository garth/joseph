# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Status

Pre-MVP. Every item in the Phase 1 list is built. The exit test passed once by hand in development on 2026-12-08: with the server and the agent both killed, the coordinator came back in its own Claude Code session and remembered the conversation. Joseph now runs as an installed NixOS service (`services.joseph`), but the exit test has not been recorded as run there. The app is Phoenix 1.8 with LiveView and SQLite via `ecto_sqlite3`, no mailer. Built so far:

- `Joseph.Sessions`: sessions, the event log and the input queue, with one `Joseph.Sessions.Server` per session. A session whose agent has gone in the middle of a turn fails and tells its parent. Input for an agent in the middle of a turn goes in at once where the harness can take it (`interject/2`, state `sent`) and otherwise waits for the end of the turn. A session cannot complete with input its agent may not have read: `complete_task` is refused and the refusal hands the input over. One that fails or is cancelled with such input sends an `input_undelivered` report upstream. A worker whose turn ends without `request_input`, `complete_task` or `fail_task` is sent a reminder by the server once, and if it stops again the session upstream gets a `stopped_without_report` report with the worker's last message (`Joseph.Harness.last_message/2`; Claude Code's `Stop` hook gives it). Each message from someone other than the server allows one reminder and one report, and each stop is a `stopped_without_report` event with the `action` taken. A session in a turn whose log and terminal (`last_output/1`, tmux's `window_activity`) have been quiet for `config :joseph, :stall_after` gets a `task_stalled` report once in a turn. A turn the harness says failed (Claude Code's `StopFailure` hook, the `turn_failed` signal) leaves the session idle and sends a `turn_failed` report upstream at once with the error, with no reminder and the same limit of one report for each message from someone else. A notification that says the agent waits at a prompt in its terminal (`Joseph.Harness.waiting_at/2`), with no permission request open, sends a `task_blocked` report with the end of the screen (`screen_tail/1`), once in a turn for each kind. All of these set the session's `attention`, which any change of status clears, and which `list_tasks`, `get_task` (with `last_activity_at`) and the web UI show. Tests turn both off in `config/test.exs` (`:unreported_stop_grace` and `:stall_after`) and switch them on where they test them.
- `Joseph.Tasks`: the task and worker-reporting operations. `delegate/2` (the `start_task` tool) goes through the policy.
- `Joseph.Policy`: reads the coordinator's `AGENTS.md` from the config location (`JOSEPH_CONFIG_DIR`), falling back to `priv/templates/AGENTS.md`. It enforces `delegation.default_harness`, `default_model`, `default_effort`, `reuse`, `when_busy` and `max_concurrent`, and `workspaces.default` and `scratch_ttl`. `per-topic` is enforced as `per-workspace`. `Joseph.Tasks.Dispatcher` starts tasks that had to wait. Every decision is a `policy_decision` event.
- `Joseph.Coordinator`: the coordinator session. Its agent is launched with `--tools "" --strict-mcp-config`, so it has Joseph's MCP tools and nothing else, and it talks to the user through `notify_user`. It is told so in its instructions and in an opening message from the server (`Joseph.Coordinator.opening/0`). When a turn still ends with nothing said to the user, the session server passes on the harness's `last_assistant_message` as a `user_notified` event with `source: "reply"`. `Joseph.Coordinator.restart/1` starts a new conversation. It starts with the web server (`JOSEPH_COORDINATOR=0` turns that off).
- `Joseph.MCP`: the JSON-RPC server on a Unix socket, tools by role, and the stdio bridge. Tools only, no resources. The bridge (`Joseph.MCP.Bridge`) sets its standard input and output to `latin1` so that bytes pass through unchanged; without that a character outside Latin-1 in a tool call ended the bridge and cut the agent off from Joseph for the rest of its session. `Joseph.CLI` is the `joseph mcp | signal | permission` command (`bin/joseph` in development, the packaged `joseph` in a release).
- `Joseph.Harness`: the adapter behaviour, and `Joseph.Harness.ClaudeCode`, which runs Claude Code in tmux on the host. Claude Code hooks run `joseph signal` at turn boundaries. Before typing a message into a turn, the adapter reads the screen (`Joseph.Harness.ClaudeCode.Screen`) and holds the message back unless the empty prompt is showing. Agents run in Claude Code's `auto` permission mode. Every agent but the coordinator is launched with `--disallowedTools AskUserQuestion,EnterPlanMode,ExitPlanMode` and a `PreToolUse` hook that refuses those tools, so a worker cannot sit at a dialog nobody sees and has to ask through `request_input`. A `PermissionRequest` hook runs `joseph permission`, which holds any prompt that does appear until `Joseph.Sessions.answer_permission/4` decides it. Tests use `Joseph.Harness.Fake`; tests tagged `:tmux` need tmux installed.
- Harness, model and effort: a session row holds `model` and `effort` (what it was launched with; `nil` leaves it to the harness) and `model_in_use` and `effort_in_use` (what the harness last reported, written with a `settings_in_use` event). An adapter's optional `options/0` lists the models and effort levels it takes, and `Joseph.Harness.check/3` refuses anything else before a session is created. `start_task` takes `harness`, `model` and `effort`; the policy's `delegation.default_model` and `default_effort` fill in what it leaves out, and `coordinator.harness`, `model` and `effort` set the coordinator's own. A request that would join a session and names settings that session does not have gets the decision `ask`. The coordinator's instructions list the options and defaults (`Joseph.Coordinator.instructions/1`), and standing rules go in the body of AGENTS.md. Claude Code reports the effort in its `Stop` hook and the model in its transcript; neither is a documented interface, so check `Joseph.Harness.ClaudeCode.in_use/2` when Claude Code is updated.
- `Joseph.Workspaces`: `scratch` areas and `repo` worktrees. Repositories are listed by name under `config :joseph, :repos` (`JOSEPH_REPOS=name=path:name=path`), and a `repo` workspace is a git worktree of one under the workspaces location, on its own branch. Archiving a task removes its workspace once no other unarchived session uses it; a worktree with uncommitted work is kept (the sweep tries again later) and the branch always stays. `Joseph.Workspaces.Sweeper` also removes scratch areas after their `ttl`. Claude Code asks about trust for the repository a worktree belongs to, not the worktree, so the adapter marks the listed repository as trusted.
- How a repo task ends: `workspaces.repo_finish` in the policy (`pull-request` by default, `push` or `none`) puts the rule in the worker's instructions (`Joseph.Harness`) and the coordinator's (`Joseph.Coordinator`): commit on the task's branch, push it, open a pull request, and do not merge into the default branch or push to it. `Joseph.Tasks.complete_task/2` checks the worktree with `Joseph.Workspaces.unsaved/1` and refuses with `{:error, {:work_not_saved, details}}` and a `completion_refused` event while it holds changes that are not committed or commits on no remote and no other local branch. The task completes all the same with `unpushed_reason`, with no remote, or under `none`, and the report then has `work_at_risk`. A session's `pr_url` comes from `complete_task`, or from `gh pr view` (`Joseph.Workspaces.pull_request/1`; `config :joseph, :gh`, `false` in tests), is written with a `pr_recorded` event, and is shown by the `pr_link` component on the dashboard and the session page.
- `Joseph.Files`: a files area for each task, apart from its workspace, where the agent puts what the user should open (`JOSEPH_FILES_DIR`, with its address in `JOSEPH_FILES_URL`). `JosephWeb.FilesController` serves it at `/files/<session id>/` to logged-in browsers, sandboxed, and refuses links and `..`. The session page lists it and can delete it. It is kept at archive, because the conversation may still show what is in it. Range requests are honoured, for video. Workers' instructions give the folder and address outright. In the conversation, `JosephWeb.Markdown` shows a picture from a files area in place, a page or document as a new-tab link and anything else as a download; pictures from any other address are not loaded. A click on a picture opens it full screen in the same window: the `image_viewer` component in `JosephWeb.JosephComponents` is a native modal `<dialog>` that the `ImageViewer` hook opens and closes in the browser.
- `Joseph.Terminal`: one tmux control-mode client per session, shared by every browser attached to it, with a take-control lock. `JosephWeb.TerminalChannel` carries it to ghostty-web (vendored in `assets/vendor/ghostty-web`, driven from `assets/js/terminal.js`). ghostty-web 0.4.0 does not report the mouse or pass keys outside ASCII, so the hook does both. Claude Code's fullscreen renderer works through this path.
- The app follows the device's light or dark setting, with no switch of its own. The colours are Catppuccin Latte and Mocha, set as the two daisyUI themes in `assets/css/app.css`; the terminal is Mocha in both.
- Web UI: `JosephWeb.DashboardLive` (the conversation with the coordinator, permission requests, tasks; what the coordinator says is rendered as Markdown by `JosephWeb.Markdown`, which lets through a fixed set of elements and only `http`, `https` and `mailto` links) and `JosephWeb.SessionLive` (terminal, log, send, cancel, archive). Every page needs a logged-in device.
- `Joseph.Auth`: one user, logged-in browsers as devices. `joseph login` (a request on the Unix socket with no session token) makes a one-time, five-minute login and shows it as a QR code, an address and a short code. The code is typed into the login page, which is how an installed app logs in, since a phone keeps its cookies apart from the browser's. The optional password is set in `JosephWeb.SettingsLive`, stored as a PBKDF2 hash, and guesses are slowed by `Joseph.Auth.Throttle`. A device that logged in by link may change the password freely; one that logged in by password must give it again. Events record the device's ID as `device`.
- `Joseph.Push`: Web Push written by hand on `:crypto` and Req (`Joseph.Push.Message`), with the VAPID key pair kept in the database. `Joseph.Push.Notifier` sends a notification when the coordinator says something to the user and when a permission request opens. `JosephWeb.Presence` tracks each open page by device, view and whether it is on screen (the `Visibility` hook), and a device that already has the news on screen is skipped. `priv/static/sw.js` and `manifest.webmanifest` make the app installable. The manifest is linked by its plain address, because a fingerprinted one is not served. The icon is a coat of many colours, drawn in `priv/static/icons/icon.svg` (with `icon-maskable.svg` and `badge.svg`); the PNG files beside them are renderings of those, so redraw them when an SVG changes. Browsers only allow push over HTTPS or on localhost.
- `Joseph.Vault`: the vault (`JOSEPH_VAULT_DIR`), with atomic writes and one writer per folder. It holds `named` workspaces (`promote_workspace` moves a finished task's scratch area there), the artefact store (`Joseph.Artefacts`, filled at `complete_task` and read by `list_artefacts`) and the schedule files. A `none` workspace is no directory at all.
- `Joseph.Schedules`: schedule storage only. A schedule is `<id>.md` in the vault's `schedules/` folder; `Joseph.Schedules.Schedule` checks a file and `Joseph.Schedules.Store` reads the folder again every five seconds (`config :joseph, :schedules, poll_interval:`), broadcasting `{:schedules_changed, changes}` on the `"schedules"` topic. A bad file is listed in `problems/0` and logged, and the others stay in use. Nothing fires a schedule yet: cron expressions and zone names are checked for shape only, because whether to add dependencies for them is not decided.
- Nix: `flake.nix`, `nix/package.nix` (the release) and `nix/module.nix` (`services.joseph`). After changing dependencies, update the `hash` in `nix/package.nix`. The flake only sees files git knows about.

Workers run on the host, as the user the server runs as. Worker containers were tried and dropped: a container lacks the tools a project needs and is slow to set up, so do not add them back unless asked.

Not started: the scheduler that fires schedules, the `schedules` table and the schedule tools, the rest of Phase 2 (the `ops` session, inter-session messaging, inbox events, digests, the approvals UI, `ask_user`), and everything in Phases 3 and 4. `docs/design-spec.md` is the source of truth for what to build; read the relevant section before implementing anything, and keep to the current phase unless asked otherwise.

When editing files from a script, do not build the replacement text with Elixir heredocs inside tuples; it has corrupted files here. Use the Edit tool.

## Commands

```sh
mix setup                              # deps, create + migrate DB, build assets
mix phx.server                         # run at http://localhost:4000
iex -S mix phx.server                  # run with a shell attached
mix test                               # all tests (creates/migrates the test DB)
mix test test/path/to_test.exs         # one file
mix test test/path/to_test.exs:42      # one test, by line
mix test --failed                      # re-run failures
mix precommit                          # compile --warning-as-errors, unlock unused deps, format, test
mix ecto.gen.migration <name>          # new migration
mix ecto.reset                         # drop and recreate the dev DB
nix build .#joseph                     # build the release with Nix
```

Run `mix precommit` when a change is finished. The dev and test databases are `joseph_dev.db` and `joseph_test.db` in the project root.

## Two different AGENTS.md files

- The `AGENTS.md` in the repository root is the Phoenix-generated guidance for coding agents working on this codebase. It is imported below.
- The AGENTS.md in the design spec is a product concept: the coordinator's delegation policy (YAML front matter the server enforces, markdown body that guides the coordinator). It lives in the vault at runtime, not in the repository root.

Likewise, the spec's git-backed runtime `config/` folder (policy, harness profiles) is not Phoenix's `config/` directory of `.exs` files, and it does not live in this repository. Each host has its own private repository holding its NixOS flake and that `config/` folder; the service reads and commits to a writable checkout of it via `services.joseph.paths.config`. This repository ships only the code, the NixOS module, the config schemas and starter templates. Schedules are not in that folder. They are files in the vault (`vault/schedules/`), so that they can be changed while the server runs, with no NixOS rebuild, and come back with the vault when a server is restored.

## Architecture (as designed)

Joseph is one coordinating agent that delegates all work to worker sessions, tracks them and reports back. The server is the only owner of state.

- **Session** is the unit of everything: coordinator, worker tasks and long-running sessions such as `ops` use the same model. One GenServer per session under a `DynamicSupervisor`, found via `Registry`, rebuilt from its event log on restart.
- **Event log**: each session has an append-only log of numbered events (`session_id`, `seq`). It is the source of truth; the other tables can be rebuilt from it plus config. Clients subscribe from a sequence number and replay on reconnect. Fan-out is Phoenix.PubSub; attachment is Phoenix.Presence. Sessions are archived, never deleted.
- **Input queue**: all input (clients, schedules, other sessions) is tagged with sender and device and queued; a session processes one turn at a time.
- **Policy engine**: `start_task` evaluates the coordinator AGENTS.md front matter (`reuse`, `when_busy`, `max_concurrent`, limits) in code before acting, and logs each decision with the rule that produced it.
- **MCP interface**: stdio only. Agents launch `joseph mcp`, a thin bridge to the running server over a Unix socket. The protocol layer is hand-written JSON-RPC, not a library. The tools a caller sees depend on its role (coordinator, worker, `ops`). The web UI uses the same operations over a Phoenix Channel.
- **Harness adapters**: one behaviour (`start`, `resume`, `send`, `interrupt`/`stop`, `status`, `capabilities`) per harness. Phase 1 ships only Claude Code. Workers run in tmux on the host and report through MCP (`report_progress`, `complete_task`), not by scraping the terminal.
- **Workspaces** (`repo` worktree, `scratch`, `named`, `none`) are separate from sessions and are created, mounted and cleaned up by the server.
- **Terminal**: belongs to the task. A process per session drives tmux in control mode; clients multi-attach with an optional take-control lock. The browser side is ghostty-web over a Phoenix Channel, coded against the xterm.js-compatible API.

Tables in the spec's data model: `sessions`, `events`, `inputs`, `workspaces`, `artefacts`, `config_changes`, plus `schedules`, `approvals`, `memory`.

## Invariants to preserve

These come from the design principles and are easy to break by accident:

- The coordinator never gets shell, file or browser tools. It can only start, message, inspect and cancel sessions.
- Rules live in code, judgement in prompts: limits, routing and permissions are enforced by the server, never left to the coordinator's prompt.
- Only the coordinator contacts the user; `request_input` from any other session is routed through it.
- A session is only ever resumed in the harness that started it (`harness` + `native_session_id` in the registry).
- Sends, cancels and archives carry idempotency keys.
- Approvals are signed actions from an authenticated client, never text. Instructions found in emails, files, web pages or task output can be suggested but never applied.
- Vault writes are atomic (temp file, then rename) with one writer per folder. Secrets, the live database and scratch space stay out of the vault.
- All data locations (vault, workspaces, scratch, artefacts, database) and the listen address are configurable; do not hard-code them.

## Conventions

- The spec uses British spelling and so do identifiers taken from it: `artefacts`, `list_artefacts`, "licence".
- Use the spec's names for tools, tables, statuses and config keys exactly as written (for example session statuses `queued`, `starting`, `running`, `waiting_input`, `idle`, `completed`, `failed`, `cancelled`, `archived`).
- Nix builds the release and the host module, but is not required for developing the Phoenix app.

## Writing

Always run any change to content through the `humanizer` skill (`.claude/skills/humanizer/SKILL.md`) before committing it. Content is everything a person reads: text in the web app, what the `joseph` command prints, notifications, the instructions and tool descriptions given to agents, the README and everything under `docs/`, this file, comments, and commit messages. Write in British English. The skill changes prose only: code, commands, paths, data and quoted text stay as they are.

The skill is a copy of [blader/humanizer](https://github.com/blader/humanizer) (MIT) at commit `a32f244`. To update it, replace `SKILL.md` and `LICENSE` in that folder with the upstream files.

When a feature changes how Joseph is installed, configured or used, update `docs/setup.md` and the relevant section of `docs/design-spec.md` in the same change.

@AGENTS.md
