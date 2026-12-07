# Joseph — Design Spec

Dec 7, 2026 · @Garth

## Overview

Joseph is a self-hosted system with one coordinating agent the user talks to. The coordinator delegates all real work to separate sessions, tracks them, and reports back with summaries. It is agent-agnostic: any MCP-capable agent can act as coordinator, and any supported harness can run as a worker.

**Goals**

- One conversation partner (text, voice, any device) that delegates, tracks and summarises.
- Workers that behave like persistent terminal sessions: started, resumed, attached to and archived reliably.
- Delegation behaviour configured in AGENTS.md and enforced by the server, not left to prompting alone.
- The whole system, host included, versioned as code and manageable by the coordinator itself.

**Scope.** Joseph is source-available under the PolyForm Noncommercial 1.0.0 licence at [github.com/garth/joseph](https://github.com/garth/joseph), and runs entirely on a single machine. Network security, file sync and backups are left to the user; Joseph only needs configurable locations on disk and a configurable listen address.

**Contributions.** Contributors sign a short contributor licence agreement (CLA), checked on each pull request by a CLA bot. In it they confirm they have the right to submit their work, and grant the maintainer a perpetual, irrevocable licence to use, modify, sublicense and relicense it, including commercially. Contributors keep their copyright; everyone else receives contributions under the project's licence. Exceptions are agreed case by case. CONTRIBUTING.md explains this.

## Design principles

1. **Delegation by construction.** The coordinator has no shell, file or browser tools. It can only start, message, inspect and cancel sessions, so all work is delegated.
2. **The server owns state.** Sessions, terminals, queues and history live on the server. Clients only attach, detach and send input.
3. **Rules in code, judgement in prompts.** AGENTS.md guides the coordinator; limits, routing and permissions are enforced by the server.
4. **Agent-agnostic.** Coordinator and workers are interchangeable harnesses behind one MCP interface.
5. **Everything is an event.** Every session is an append-only, numbered event stream that any number of clients can follow and replay.
6. **Everything is versioned.** Host, service and runtime configuration live in git; every change records its reason and origin.
7. **One voice to the user.** Only the coordinator contacts the user; other sessions and schedules go through it.
8. **Provenance over trust.** Instructions found in emails, files, web pages or task output can be suggested, never applied, without the user.

## Architecture

&#91;embedded content: Joseph architecture · clients, server, workers, storage\]

Clients attach to sessions through one gateway; the coordinator only starts, messages and reads worker sessions, and workers report back through the same MCP server. Push notifications are outbound only.

## Sessions and multi-client access

A session is the unit of everything: the coordinator conversation, each worker task and long-running sessions such as `ops` are all sessions with the same model.

**Event log.** Each session has an append-only log of numbered events: messages, tool calls, status changes, terminal output, approvals and decisions. Clients subscribe from a sequence number; a reconnecting client sends the last number it saw and replays from there. Sessions are archived, never deleted.

**Input queue.** Any client, schedule or session can send input. Each message is tagged with sender and device and queued; the agent processes one turn at a time, so concurrent input never corrupts a session.

**Attach model.**

- Any number of clients attach to any session at once: the web app, a phone, Claude Code or Codex over MCP, voice.
- Terminal access is tmux-style multi-attach with an optional *take control* lock: one client types, others watch.
- Presence records who is attached from which device; the coordinator uses it to choose how and when to reach the user.

**Coordination rules.**

- Approvals: the first answer from an authenticated client wins; other clients see it as resolved.
- Sends, cancels and archives carry idempotency keys, so retries and stale clients are harmless.
- Clients connect *to* the coordinator session; they are never coordinators themselves. One brain, many windows.

**Resume.** The registry stores each session's harness, native session ID, container and workspace. A session is only ever resumed in the harness that started it.

## Workspaces and the vault

A workspace is separate from a session: each task declares the workspace it needs, and the server creates, mounts and cleans it up.

| Type | What it is | Lifetime |
| --- | --- | --- |
| `repo` | A git worktree on its own branch, named after the ticket (e.g. `WEB-12-fix-login`) | Until the task is archived; the branch stays |
| `scratch` | A temporary directory for one-off work | Deleted on archive or after `scratch_ttl` |
| `named` | A persistent non-repo area, e.g. `research/espresso` | Until deleted by the user |
| `none` | No filesystem; tool-only tasks such as email or calendar | n/a |

Tasks hand outputs to an artefact store via `complete_task(…, artefacts)` before any scratch area is removed. `promote_workspace` turns a scratch area worth keeping into a named one.

**The vault** is a directory for everything worth keeping. Its location is configurable (default `/var/lib/joseph/vault`), as are the locations of workspaces, scratch areas, artefacts and the database. Sync and backup are up to the user: point any tool (Resilio Sync, Syncthing, restic, filesystem snapshots) at these directories.

```
vault/
  coordinator/   AGENTS.md, memory, standing rules
  workspaces/    named workspaces
  artefacts/     task outputs, by date/task
  schedules/     schedule definitions
  inbox/         dropped files become events
  digests/       daily summaries as markdown
```

- **Paths:** set per directory in the service config (`services.joseph.paths.*` on NixOS, a config file elsewhere).
- **Kept out of the vault by default:** repo worktrees (git syncs them), the live database file, scratch space and container layers, secrets.
- **Sync-friendly writes:** atomic (temp file, then rename) and one writer per folder, so external sync tools never see half-written files or create conflict copies. Workers get only their own folder writable.
- **Inbox:** the server watches `inbox/`; a dropped file becomes an event for the coordinator.

## Coordinator and delegation policy

The coordinator is one long-running session, owned by the server, running whichever harness the user configures for it; the MVP ships a Claude Code adapter. Its tools are limited to task management, messaging, memory, configuration and notifying the user.

**AGENTS.md** holds both layers: YAML front matter the server enforces, and a markdown body that guides the coordinator's judgement.

```markdown
---
delegation:
  default_harness: claude-code
  reuse: per-workspace     # new | per-workspace | per-topic
  when_busy: queue         # queue | new-session | ask
  max_concurrent: 4
workspaces:
  default: scratch
  scratch_ttl: 7d
  repo_mode: worktree      # worktree | clone
harnesses:
  code: claude-code
  research: claude-code
interrupts:
  always: [approval_needed, task_failed]
  digest: [task_completed]
---

# How to coordinate

- Never do work yourself; always delegate.
- Check list_tasks for an existing session on the same
  workspace or topic and prefer continuing it.
- Briefs include goal, context, acceptance criteria and
  what to report back.
- Summaries: outcome, what changed, what needs attention.
```

**Enforcement.** `start_task` evaluates the policy before acting. If `reuse: per-workspace` and a session for that workspace is active, the request is routed into that session's queue and the call returns the session it joined. Concurrency limits, allowed harnesses and interrupt rules are applied in code. Every decision is logged with the rule that produced it.

**Reuse by workspace type.** `repo` and `named` workspaces reuse the active session on that workspace or queue behind it. `scratch` and `none` start a new session unless the coordinator explicitly continues a referenced task.

**Summaries.** Workers finish with `complete_task(outcome, changes, artefacts, needs_attention)`, so every result has the same shape. The coordinator aggregates these for digests and status questions, linking back to each session.

**Configuration layers.**

1. Coordinator AGENTS.md: delegation, priorities, reporting.
2. Each repo's own AGENTS.md or CLAUDE.md: loaded by its workers as usual.
3. User memory: standing preferences such as working hours and key people.

Each task records the config version it ran under.

## Messaging and scheduling

Sessions can message each other through the server, which makes a dedicated cron agent unnecessary: the scheduler only sends messages, and any judgement happens in an ordinary long-running session such as `ops`.

**Inter-session messaging.** `send_message(to, body)` goes through the server and is logged with sender, chain ID and hop count. Guardrails:

- By default any session may message any other; policy can narrow this where wanted.
- Only the coordinator contacts the user; `request_input` from any session is routed through it.
- Limits exist only to catch loops and wasted time or tokens, not to restrict the system. When one trips, the chain is paused and handed to the coordinator, which can extend it, stop it or ask the user. Nothing is dropped silently.

| Limit | Default | When it trips |
| --- | --- | --- |
| Hops per chain | 12 | Pause chain, escalate to coordinator |
| Messages per chain | 60 per hour | Pause chain, escalate to coordinator |
| Identical message repeated | 3 in a row | Flag as a loop, pause chain |
| Budget per chain | 4 h wall time or 5 M tokens | Coordinator decides to extend or stop |
| Budget per task | 8 h wall time or 10 M tokens | Coordinator decides to extend or stop |

All limits are configurable under `limits:` in the AGENTS.md front matter; `0` disables a limit.

**Scheduler.** A non-AI service that fires schedules with correct time zones (`America/Toronto`, including daylight-saving changes), missed-run handling and overlap rules. A firing either starts a new session from a template or sends a message to an existing session.

**Schedules are files** in `vault/schedules/`, also created by the coordinator via `create_schedule`:

```markdown
---
id: weekly-deps
when: "0 7 * * MON"        # or: every: 6h / at: 2026-12-20T09:00
tz: America/Toronto
action: new-session        # new-session | send-to-session
workspace: { type: repo, repo: albaticket }
harness: claude-code
overlap: skip              # skip | queue | parallel
missed: run-once           # skip | run-once | run-all
report: digest             # digest | interrupt | silent-unless-attention
---
Check for outdated NuGet and npm packages, update patch
versions, run the tests, and open a PR if they pass.
```

**Reporting.** Scheduled tasks carry `origin: schedule/<id>`. The coordinator applies the schedule's `report` setting with the user's interrupt rules and presence. A schedule that fails repeatedly pauses itself and the coordinator reports it. Scheduled runs count towards `max_concurrent` and can run at lower priority than user-started tasks.

## MCP interface

Joseph is a local MCP server over stdio. An agent launches `joseph mcp`, a thin bridge that connects to the running server over a Unix socket, so each agent gets its own MCP session and any number can be connected at once. There is no network MCP endpoint; remote use goes through the web app. The protocol layer is hand-written JSON-RPC, modelled on existing in-house Elixir MCP projects. Which tools a caller sees depends on its role.

| Group | Tools | Used by |
| --- | --- | --- |
| Tasks | `start_task`, `list_tasks`, `get_task`, `send_to_task`, `cancel_task`, `archive_task` | Coordinator, `ops` |
| Messaging | `send_message`, `list_events` | Coordinator, workers (by policy) |
| User | `notify_user`, `ask_user` | Coordinator only |
| Worker reporting | `report_progress`, `request_input`, `complete_task`, `fail_task` | Workers |
| Workspaces | `promote_workspace`, `list_artefacts` | Coordinator |
| Schedules | `create_schedule`, `list_schedules`, `pause_schedule` | Coordinator |
| Memory | `get_memory`, `set_memory` | Coordinator |
| Config | `get_config`, `list_config`, `diff_config`, `propose_change`, `apply_change`, `rollback`, `config_history` | Coordinator, UI |

**Resources.** Sessions, tasks, schedules and config files are exposed as MCP resources with subscriptions, so MCP clients receive live updates instead of polling. The web app and voice client use the same operations over a Phoenix Channel.

## Harness adapters

Each harness (Claude Code, Codex, Gemini CLI, OpenCode, a local model) sits behind a small adapter with one interface. Where a harness supports the Agent Client Protocol (ACP), the adapter uses it; otherwise a generic adapter drives the CLI inside tmux.

| Operation | Purpose |
| --- | --- |
| `start(brief, workspace, config)` | Launch in its container; return the native session ID |
| `resume(native_id)` | Reattach to the same harness session |
| `send(input)` | Deliver the next queued message |
| `interrupt()` / `stop()` | Pause the current turn / end the session |
| `status()` | Running, idle, waiting for input, exited |
| `capabilities()` | MCP support, resume support, structured output |

**Rules.**

- Every worker gets the Joseph MCP server, so status arrives through `report_progress` and `complete_task` rather than being scraped from terminal output.
- The registry stores `harness` and `native_session_id` per task; resume never crosses harnesses.
- Worker containers are built with Nix from pinned versions, so a task can be re-run with the same toolchain.
- Credentials are injected per harness from the host's secrets, never from the vault.

## Terminal

The terminal belongs to the task, not to a browser tab. Each worker runs inside tmux in its container; clients attach and detach without affecting the process.

**Server side.** A terminal process per session drives tmux in control mode and feeds output through libghostty-vt, so the server always holds the authoritative screen state. It runs as a separate OS process (port), so a native crash cannot take down the server.

- New or reconnecting clients receive a screen snapshot plus recent scrollback, then live output. Attaching is instant even for sessions running for hours.
- The coordinator can read any worker's screen as clean text when a harness has no structured status.

**Client side.** The web client uses [ghostty-web](https://github.com/coder/ghostty-web), Ghostty's parser compiled to WebAssembly behind an xterm.js-compatible API. Code targets that API so the renderer can be swapped: wterm (DOM rendering, worth testing for mobile selection and accessibility) or restty (WebGPU, early) are drop-in candidates.

**Input.** Terminal input respects the *take control* lock from the attach model. Switching sessions only changes the subscription; nothing is torn down or reloaded.

## Self-configuration and safety

The coordinator can reconfigure the whole system on request, through AGENTS.md edits or the config tools, within risk tiers it cannot change on its own.

**Config as code.** AGENTS.md, delegation policy, schedules, harness profiles, workspace defaults, interrupt and messaging rules live in the git-backed `config/` folder of the host repository (see [Host](#host-nixos-reference-platform)), validated against schemas that ship with Joseph. `propose_change` validates and dry-runs a change and returns the diff; `apply_change` commits it with reason and origin; the server hot-reloads.

| Tier | Examples | Behaviour |
| --- | --- | --- |
| Auto-apply, then notify | AGENTS.md wording, adding or editing a schedule, digest format, default harness | Applied immediately, reported in the next update |
| Needs approval | Concurrency and budgets, interrupt rules, messaging permissions, workspace mounts, new harness tools or credentials | Diff shown; applied after the user approves |
| User only | Removing approval requirements, disabling the audit log, changing who may approve, secrets | Only from an authenticated client UI; never by an agent |

**Approvals** are signed actions from the user's authenticated clients, never a "yes" in text. Text in an email or file claiming approval has no effect.

**Provenance.** Every change request records where its instruction came from. Changes apply only when the chain leads to a message from the user; instructions found in emails, inbox files, web pages or task output can be suggested, never applied.

**Safe apply.** After each change a health check runs (config loads, coordinator responds, schedules parse). On failure the change is rolled back automatically and the user is told.

**Host changes** (packages, services, firewall) are a separate path: the coordinator starts a task that edits the NixOS flake and opens a proposal; `nixos-rebuild` runs only after user approval.

## Host: NixOS reference platform

Joseph runs anywhere, but a dedicated NixOS host is the reference platform because every change to the machine is versioned. The current host is a Minisforum UM773 (Ryzen 7 7735HS, 64 GB RAM, btrfs) named `joseph`.

**One host repository, two apply paths.** Each host has its own private repository, separate from the Joseph source, which it uses as a flake input. It holds both the host flake and the runtime config.

- **Host flake** (changes rarely, applied with `nixos-rebuild`): OS, users, Docker, Joseph as `services.joseph.enable = true;` with `services.joseph.paths.*` for data locations, pinned harness versions in `flake.lock`, Nix-built worker images (`dockerTools`), secrets via sops-nix or agenix.
- **Runtime config** (changes often, hot-reloaded): AGENTS.md, policy, schedules, harness profiles, in the repository's `config/` folder. `services.joseph.paths.config` points the service at that folder in a writable checkout of the repository (for example in the user's home), not at the flake's copy in the Nix store, which is read-only and could not take the coordinator's commits.

**Storage.** btrfs subvolumes for `/`, `/home`, `/nix`, `/var` and the vault, mounted with `compress=zstd,noatime`; Docker uses the `overlay2` storage driver; monthly scrub.

**Recovery.** `disko` declares the disk layout and `nixos-anywhere` installs it, so a replacement machine is one command from the laptop. Data directories are restored from the user's own backups.

**Access.** Network exposure is the user's choice (VPN, firewall, reverse proxy). Joseph binds its web app to a configurable address, localhost by default. Deploys run from the laptop with `nixos-rebuild switch --target-host joseph`, or through an approved coordinator proposal.

**Portability.** The same flake can build Docker images and a compose file for other Linux hosts, or use nix-darwin on a Mac. The NixOS module ships as a flake in the Joseph repository; upstreaming to nixpkgs can come later.

## Tech stack

The server is Elixir/OTP with Phoenix, because supervised processes, PubSub and Presence match the problem directly.

| Concern | Choice |
| --- | --- |
| Session process | One GenServer per session under a `DynamicSupervisor`, located via `Registry`; restarts from its event log |
| Fan-out to clients | Phoenix.PubSub |
| Who is attached | Phoenix.Presence |
| Persistence | Ecto + SQLite via ecto\_sqlite3 in WAL mode (event log, registry, schedules index); file location configurable, backup left to the user |
| Scheduler, inbox watcher, policy engine, adapters | Supervised OTP processes |
| Terminal | tmux control mode (`tmux -CC`) driven by a GenServer, or `erlexec` for a PTY; libghostty-vt in a separate port process |
| MCP server | stdio only, via a joseph mcp bridge over a local Unix socket; hand-written JSON-RPC modelled on existing in-house Elixir MCP code |
| Web UI | Phoenix LiveView for dashboard, sessions, config diffs, approvals and schedules |
| Terminal and voice in the browser | LiveView hooks: ghostty-web over a Phoenix Channel; push-to-talk audio |
| Rich components | LiveSvelte where Svelte components are a better fit |
| Notifications | Web Push to the installed PWA |

**Mobile.** The LiveView app is installed on the phone as a PWA and receives Web Push notifications. LiveView needs a live connection and reconnects cleanly; if the PWA cannot cover everything, a native mobile app can be added later over the same Channels without server changes.

**Alternative considered.** .NET with Orleans or Akka.NET offers a similar actor model in a familiar stack, but Presence, PubSub fan-out and live UI updates would have to be built by hand.

## Data model

Six core tables in SQLite; the event log is the source of truth and everything else can be rebuilt from it plus config.

| Table | Key fields |
| --- | --- |
| `sessions` | id, kind (coordinator / worker / long-running), name, status, harness, native\_session\_id, container\_id, workspace\_id, parent\_id, origin (user / schedule/\<id> / session/\<id>), priority, config\_version, created\_at, archived\_at |
| `events` | session\_id, seq, type, sender, device, chain\_id, hop, payload (JSON), inserted\_at |
| `inputs` | session\_id, seq, sender, device, idempotency\_key, body, state (queued / delivered / cancelled) |
| `workspaces` | id, type (repo / scratch / named / none), path, repo, branch, vault\_path, ttl, promoted\_at |
| `artefacts` | id, session\_id, workspace\_id, path, vault\_path, kind, summary |
| `config_changes` | id, files, diff, reason, origin\_chain, tier, status (proposed / approved / applied / rolled\_back), approved\_by, git\_sha |

Supporting tables: `schedules` (index of the files in `vault/schedules/`, last and next run, failure count), `approvals` (request, resolved\_by, device, signature), `memory` (key, value, source).

**Session status values:** `queued`, `starting`, `running`, `waiting_input`, `idle`, `completed`, `failed`, `cancelled`, `archived`.

## MVP scope and roadmap

The MVP proves one loop end to end: "Fix AlbaTicket ticket X and run the e2e tests" is delegated, tracked and reported back, with the session reachable from two clients at once.

1. **Phase 1 — core loop (MVP)**
   - Phoenix app with session GenServers, event log and input queue in SQLite
   - MCP server (task and worker-reporting tools) over stdio
   - Claude Code adapter in a Nix-built Docker image with tmux; `repo` and `scratch` workspaces
   - Coordinator session with AGENTS.md front matter enforced for `reuse`, `when_busy`, `max_concurrent`
   - LiveView dashboard and session view; ghostty-web terminal with multi-attach
   - NixOS module `services.joseph`
   - *Exit:* the loop above works, survives a server restart, and resumes in the right harness
2. **Phase 2 — everyday use**
   - Scheduler and schedule files; `ops` long-running session; inter-session messaging with guardrails
   - Vault with configurable paths and inbox events; `named` workspaces and artefacts
   - PWA push notifications and digests; approvals UI
   - *Exit:* a week of daily use with scheduled runs and no lost sessions
3. **Phase 3 — self-configuration**
   - Config tools, risk tiers, provenance tracking, health check and auto-rollback
   - Coordinator-proposed host changes as flake PRs
4. **Phase 4 — breadth**
   - Second harness (Codex or Gemini CLI) to prove agent-agnosticism; alternative coordinator harness
   - Email, calendar and AlbaTicket event sources; voice (push-to-talk) and presence signals
   - Server-side libghostty-vt snapshots; native mobile app if the PWA falls short
