# Joseph's documentation

Every document in the repository, who it is for and where it stands.

## Guides

Kept up to date with the code. A change to how Joseph is installed, configured or used changes the guide it belongs in, in the same pull request.

| Document | For | Holds |
| --- | --- | --- |
| [setup.md](setup.md) | Whoever installs and runs the server | What it needs, the install on NixOS with a reverse proxy and a first-run checklist, running from a checkout, running the editor, the health check, where things are kept, restarting, restoring |
| [using.md](using.md) | The user | Logging in, notifications, the dashboard and its task list, harness and model, files, attachments, memory, widgets, plan usage, the terminal, schedules, the editor |
| [configuration.md](configuration.md) | Whoever configures it | The NixOS options, the environment variables, the delegation policy in `AGENTS.md`, git modes and lanes, the addresses of the pages |
| [harnesses.md](harnesses.md) | Whoever runs tasks in Codex, Copilot or OpenCode | How each differs from Claude Code, installing and signing in to each, Copilot's and OpenCode's permissions and force-push guard, where the usage figures come from |
| [android.md](android.md) | Whoever builds the Android app | What the app adds, building it, installing it, connecting the phone, its notifications, adb to the phone, where the phone is |
| [dictation.md](dictation.md) | Whoever turns dictation on | How it works, the options, the hardware it needs and what was measured |
| [upgrading.md](upgrading.md) | Whoever updates a server | A dated note for each update that changed behaviour or needs a step, newest first |

## Design

| Document | Holds |
| --- | --- |
| [design-spec.md](design-spec.md) | The design as it is now and the reasons for it. Its [roadmap](design-spec.md#mvp-scope-and-roadmap) is the one place that lists what is built and what is wanted later |

## Architecture

Build notes for people and agents changing the code, one file for each area in [architecture/](architecture/). They describe modules, DOM ids, test helpers and what was checked by hand. [CLAUDE.md](../CLAUDE.md) lists them with the modules each covers. A test (`test/joseph/docs_test.exs`) fails when one of them names a module, a function or a file that no longer exists.

| File | Area |
| --- | --- |
| [sessions.md](architecture/sessions.md) | Sessions, the event log, reports upstream, tasks and progress notes |
| [joseph.md](architecture/joseph.md) | Joseph's own session, the policy, harness, model and effort |
| [conversation.md](architecture/conversation.md) | Reactions, replies, attachments, drafts |
| [history.md](architecture/history.md) | Earlier conversations, masked copies, what agents may read of a task |
| [topics.md](architecture/topics.md) | Topics, the picker, the backfill, colours |
| [mcp.md](architecture/mcp.md) | The MCP server, the bridge, the `joseph` command |
| [harnesses.md](architecture/harnesses.md) | The adapters for Claude Code, Codex, Copilot and OpenCode |
| [secrets.md](architecture/secrets.md) | Finding and masking secrets |
| [workspaces.md](architecture/workspaces.md) | Workspaces, archive clean-up, git modes, the header overlays' shared shell |
| [files.md](architecture/files.md) | Files areas and their viewers, the vault, memory |
| [terminal.md](architecture/terminal.md) | The terminal |
| [web-ui.md](architecture/web-ui.md) | The pages, the task list, motion, the phone layout, the glass look |
| [operations.md](architecture/operations.md) | Login, notifications, health and metrics, screenshots, Nix |
| [widgets.md](architecture/widgets.md) | Widgets |
| [schedules.md](architecture/schedules.md) | Schedules and time zones |
| [subscriptions.md](architecture/subscriptions.md) | MQTT subscriptions, the notifications they send and the tasks they start |
| [editor.md](architecture/editor.md) | The editor's proxy and guard |
| [dictation.md](architecture/dictation.md) | Dictation, and reading replies aloud |
| [android.md](architecture/android.md) | The Android app and the connection it keeps to the server |
| [usage.md](architecture/usage.md) | Plan usage |
| [messages.md](architecture/messages.md) | Messages between linked tasks: links, chains, limits, delivery |

## Plans and research

Records of how a feature was planned, kept as they were written. Each begins with a status line, and none is the reference for what the code does now.

| Document | Status |
| --- | --- |
| [widgets-plan.md](widgets-plan.md) | Phases 1 to 4 built, with pictures, bars and tabs; the rest (hand edits and input) dropped on 27 December 2026 |
| [topic-filter-plan.md](topic-filter-plan.md) | Phases 1, 2 and 4 built; phase 3 built and then removed on 13 December 2026 |
| [history-masking-plan.md](history-masking-plan.md) | Built and merged, with the security review that followed |
| [push-to-talk-plan.md](push-to-talk-plan.md) | Phase 1 (a key in the page) and the app's bridge built; the Flic Duo planned, waiting for the button |
<<<<<<< HEAD
| [android-phone-plan.md](android-phone-plan.md) | The connection, notifications, the adb address and "where am I now" are built; the location track is deferred |
| [subscriptions-plan.md](subscriptions-plan.md) | Proposal of 16 December 2026 for subscriptions: an MQTT topic filter plus an action, so a message can start a task or wake Joseph. Notifications (19 December 2026) and starting a task (27 December 2026) are built |
=======
| [android-phone-plan.md](android-phone-plan.md) | The connection, notifications, the adb address and "where am I now" are built; the location track was dropped on 27 December 2026 |
| [subscriptions-plan.md](subscriptions-plan.md) | Proposal of 16 December 2026 for subscriptions: an MQTT topic filter plus an action, so a message can start a task or wake Joseph. Only notifications are built (19 December 2026) |
>>>>>>> origin/master
| [agent-usage-sources.md](agent-usage-sources.md) | Research of 11 December 2026 into where each harness's usage figures can be read; phase 1 of plan usage is built on it |
| [inter-session-messaging-plan.md](inter-session-messaging-plan.md) | Proposal of 23 December 2026 for messages between tasks: links that Joseph grants, chains with limits that pause them, and a first phase for an author and a reviewer on one repository. Accepted by Garth on 23 December 2026. Phase 1 built on 23 December 2026 ([messages.md](architecture/messages.md)); the later phases dropped on 27 December 2026 |

## Elsewhere in the repository

| Document | Holds |
| --- | --- |
| [README.md](../README.md) | A short tour with screenshots |
| [CLAUDE.md](../CLAUDE.md) | Rules and hazards for agents working on the code, and the index of the architecture files |
| [AGENTS.md](../AGENTS.md) | Phoenix's generated guidance for coding agents. It is not Joseph's delegation policy, whose starter is `priv/templates/AGENTS.md` |
| [SECURITY.md](../SECURITY.md) | How to report a security fault privately |
| [CONTRIBUTING.md](../CONTRIBUTING.md) | The licence agreement and what to do before a pull request |
| [dev/screenshots/README.md](../dev/screenshots/README.md) | Retaking the screenshots, and the checks `run.sh` runs in a browser |

## Where each kind of fact lives

A fact is written in one place and linked from the others.

- What the user sees and does: [using.md](using.md).
- How it is installed, run and restored: [setup.md](setup.md).
- Settings and addresses: [configuration.md](configuration.md).
- What an update changes: [upgrading.md](upgrading.md).
- The design and its reasons: [design-spec.md](design-spec.md).
- What is built, and what is wanted later: the spec's [roadmap](design-spec.md#mvp-scope-and-roadmap).
- How the code works: [architecture/](architecture/) and the moduledocs.
- Rules for agents: [CLAUDE.md](../CLAUDE.md).
