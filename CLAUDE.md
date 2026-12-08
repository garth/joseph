# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Status

Pre-MVP, part way through Phase 1. The app is Phoenix 1.8 with LiveView and SQLite via `ecto_sqlite3`, no mailer. Built so far:

- `Joseph.Sessions`: sessions, the event log and the input queue, with one `Joseph.Sessions.Server` per session.
- `Joseph.Tasks`: the task and worker-reporting operations. `start_task` does not apply the delegation policy yet.
- `Joseph.MCP`: the JSON-RPC server on a Unix socket, tools by role, and the stdio bridge (`mix joseph.mcp` in development). Tools only, no resources.

- `Joseph.Harness`: the adapter behaviour, and `Joseph.Harness.ClaudeCode`, which runs Claude Code in tmux on the host. The session server starts the agent, hands it each delivered input and stops it. Claude Code hooks run `joseph signal` at turn boundaries (`bin/joseph` in development). Agents run in Claude Code's `auto` permission mode. A `PermissionRequest` hook runs `joseph permission`, which holds any prompt that does appear until `Joseph.Sessions.answer_permission/4` decides it; there is no UI for answering yet. Tests use `Joseph.Harness.Fake`; tests tagged `:tmux` need tmux installed.

- `Joseph.Workspaces`: `scratch` areas and `repo` worktrees. `start_task` takes a `workspace` and defaults to `scratch`. Repositories are listed by name under `config :joseph, :repos` (`JOSEPH_REPOS=name=path:name=path`), and a `repo` workspace is a git worktree of one under the workspaces location, on its own branch. Archiving a task removes its workspace once no other unarchived session uses it; a worktree with uncommitted work is kept and the branch always stays. `Joseph.Workspaces.Sweeper` removes scratch areas after their `ttl`. Until the policy engine exists, `start_task` refuses a `repo` workspace that an active session is working in. Claude Code asks about trust for the repository a worktree belongs to, not the worktree, so the adapter marks the listed repository as trusted.

Workers run on the host, as the user the server runs as. Worker containers were tried and dropped: a container lacks the tools a project needs and is slow to set up, so do not add them back unless asked.

Not started: `named` and `none` workspaces, `promote_workspace`, artefacts, policy engine, coordinator session, LiveView UI, terminal, NixOS module. The web pages are still the generated ones. `docs/design-spec.md` is the source of truth for what to build; read the relevant section before implementing anything, and keep to Phase 1 scope ("MVP scope and roadmap") unless asked otherwise.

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
```

Run `mix precommit` when a change is finished. The dev and test databases are `joseph_dev.db` and `joseph_test.db` in the project root.

## Two different AGENTS.md files

- The `AGENTS.md` in the repository root is the Phoenix-generated guidance for coding agents working on this codebase. It is imported below.
- The AGENTS.md in the design spec is a product concept: the coordinator's delegation policy (YAML front matter the server enforces, markdown body that guides the coordinator). It lives in the vault at runtime, not in the repository root.

Likewise, the spec's git-backed runtime `config/` folder (policy, schedules, harness profiles) is not Phoenix's `config/` directory of `.exs` files, and it does not live in this repository. Each host has its own private repository holding its NixOS flake and that `config/` folder; the service reads and commits to a writable checkout of it via `services.joseph.paths.config`. This repository ships only the code, the NixOS module, the config schemas and starter templates.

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
- Nix is the intended build path for worker images and the host module, but is not required for developing the Phoenix app.

@AGENTS.md
