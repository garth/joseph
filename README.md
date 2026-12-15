# Joseph

Joseph is a self-hosted system with one agent you talk to, which is called Joseph too. Joseph delegates all real work to separate worker sessions, tracks them, and reports back with summaries. The design is agent-agnostic: any MCP-capable agent can be Joseph, and any supported harness can run a worker. Three harnesses are built: Claude Code, OpenAI's Codex CLI and GitHub Copilot CLI.

The full design is in [docs/design-spec.md](docs/design-spec.md). Installing, logging in and configuring are covered in [docs/setup.md](docs/setup.md).

## What it looks like

The screenshots below come from a development server filled with made-up demo data. [dev/screenshots/README.md](dev/screenshots/README.md) says how to retake them.

![The dashboard: the conversation with Joseph on the left and the task list on the right](docs/screenshots/dashboard.webp)

*The dashboard. On the left is the conversation with Joseph: a picture a task put in its files area shows in place, a question comes with buttons to answer it in one tap, and Joseph's thumbs-up says it has taken a request on. Each message has the colour of its topic. On the right are the tasks, grouped by status and newest first in each group, each with its status, repository and branch, harness and model, how long it ran, its latest progress note and a link to its pull request. A finished task has a button to archive it, and an archived one a button to bring it back.*

![A running task's page with its live terminal, files and event log](docs/screenshots/session.webp)

*A task's page. The worker's terminal is live in the browser, and anyone with the page open can watch or type into it. The message box under it queues a message for the agent and records it in the log. On the right are the task's files and its event log, and above them its latest progress note.*

<table>
  <tr>
    <td width="33%"><img src="docs/screenshots/phone.webp" alt="The conversation with Joseph on a phone, in the dark theme, with answer buttons under a question"></td>
    <td width="33%"><img src="docs/screenshots/phone-tasks.webp" alt="The task list on a phone, opened as a sheet over the conversation"></td>
    <td width="33%"><img src="docs/screenshots/phone-menu.webp" alt="The menu on a phone, slid in from the left, with links to Home, History, Schedules with the next schedule, Memory, Settings and Server status"></td>
  </tr>
</table>

*On a phone, as an installed web app or in the Android app. The app follows the device's light or dark setting. The task list opens as a sheet over the conversation, and the menu button in the header opens the links to the other pages.*

![The schedules page with a weekday and a weekly schedule](docs/screenshots/schedules.webp)

*Schedules. Joseph makes them from what you say. The page gives each one's timing in words ("Every weekday at 07:30") and its time zone, when it fires next, the repository it works in and the brief its task starts with.*

![The memory page listing what Joseph has learnt, grouped by type](docs/screenshots/memory.webp)

*Memory. What Joseph has learnt about you and your repositories is kept in the vault as one Markdown file per fact, and this page lists, edits and deletes them.*

![The widgets overlay over the dashboard: a fitness tracker with today's calories, weight against a dashed target trend and a status, two weeks of calories as bars, the website's CI and a countdown to a holiday](docs/screenshots/widgets.webp)

*Widgets. Ask Joseph for a card that keeps a figure in view, and it builds one from a fixed set of parts: figures, bars, statuses, times, Markdown, charts and pictures. Tasks and schedules keep the figures up to date. The button in the header opens them on any page and shows a dot while something has changed since you last looked.*

<table>
  <tr>
    <td width="70%"><img src="docs/screenshots/history-conversation.webp" alt="An earlier conversation on the History page, read-only, with Joseph's question and the answer the user chose"></td>
    <td width="30%"><img src="docs/screenshots/phone-history.webp" alt="The History page on a phone, in the dark theme, listing three conversations with how each ended"></td>
  </tr>
</table>

*History. Resetting the conversation starts a new one and keeps the old one. The History overlay lists them all and searches their messages, the reader shows each one as it was, and Joseph can read them with its own tools after a reset.*

## Status

Pre-MVP, and in daily use on its own development: Joseph is now developed in Joseph. Work on this repository is done by tasks that Joseph starts from a brief and reports on, each on a task branch with a pull request that is then merged.

Phase 1 (the core loop) is built:

- Session processes with an append-only event log and input queue in SQLite
- MCP server over stdio (task and worker-reporting tools)
- Claude Code adapter running workers in tmux on the host, in `scratch` areas or git worktrees, with permission prompts passed to the web app to allow or deny
- A second adapter for OpenAI's Codex CLI and a third for GitHub Copilot CLI, so that tasks, and Joseph itself, can run in any of the three harnesses. With more than one harness, the settings have a harness for Joseph and one for tasks, and each harness keeps its own model and effort
- Joseph's own session, with the AGENTS.md delegation policy enforced by the server
- LiveView dashboard and session page. The dashboard has the conversation with Joseph, shown as Markdown, and a paged task list that can be searched and is grouped by status (Queued, Active, Paused, Finished, Archived), newest first in each group; a click on a task shows only Joseph's messages about it, and a message you are half way through can be stashed as a draft. The app follows the device's light or dark setting
- Topics: Joseph files each message and task under a topic, each topic has a colour, and the tag button above the conversation shows one topic's messages alone. Joseph renames or merges topics and moves messages between them when you ask
- Replies: a Reply button on each of Joseph's messages, so that Joseph knows which one your message answers
- Files attached to a message, by a button, a drop or a paste, which Joseph passes on to the task that does the work
- Emoji reactions both ways: Joseph can answer with an emoji, and offer a few for you to answer a question with one tap
- Progress notes from tasks on their cards, with the important ones passed on by Joseph, and how long each task has run
- Archiving and unarchiving from a task's card. An archived task's agent stops at once, and its scratch area or worktree is kept for a number of days you set in the settings (7 unless you change it), so that unarchiving within that time brings the task back as it was. An hourly sweep removes them after that, or sooner when the disk runs low
- How much of each plan's allowance is used (the Claude subscription, the ChatGPT plan behind Codex and Copilot's monthly credits), in a panel in the header and for Joseph through `get_usage`. The figures are read only while a harness is in use or has been in the last 45 minutes
- A terminal for each session, shared by every browser that has it open, with copy and paste through the browser's clipboard
- The harness, model and effort of every session, shown in the app and in the task tools as launched and as the harness reports them. You can choose them for one task in conversation, set defaults in the app's settings or in the policy, and write standing rules for Joseph in AGENTS.md
- A standing rule for tasks in a repository: commit on the task's branch, push it, open a pull request and leave the merging to you. The server does not complete a task whose work is not committed and pushed, and each task's pull request is a link in the app. `workspaces.repo_finish` in AGENTS.md changes the rule
- A git mode for each repository. In `branch`, every task works on a branch of its own and ends with a pull request. In `direct`, every task works on the default branch, one task at a time, in the listed checkout itself, which the server checks and fast-forwards before each task, and ends with a push. In `mixed`, the default, Joseph chooses for each task and a task gets a branch unless Joseph says otherwise
- A files area for each task, where a worker puts what you should open (a screenshot, a report, a page), served to logged-in browsers and shown in the conversation. Pictures open full screen, and a Markdown document opens in a reader in the app
- Login by a link from the terminal (a QR code, an address, or a short code to type, which an installed app needs) or an optional password
- Web Push notifications, held back while you are using the app on any device and from a device that already has the news on screen, and an installable web app
- An Android app (`android/`) that wraps the web app: it trusts the server's private CA, offers the camera when attaching, lets the server's pages use the microphone for dictation, takes files and text shared from other apps and saves downloads. It has no notifications yet, and the rest of what is planned for it is in issue #46
- NixOS module `services.joseph`, with a `url` option for running behind a proxy that handles HTTPS. A restart of the service leaves the agents running, and they reconnect to the server when it is back
- A workspaces overlay, opened from the header, that lists every repository, worktree, named workspace and scratch area with its size and the task that last used it
- VS Code in the browser for any workspace, when the host turns the editor on: openvscode-server behind the app's login, opened from the workspaces overlay or a task's page
- `GET /health`, a health check that needs no login, and LiveDashboard at `/dashboard/live` behind the login, with session and queue metrics, the host's CPU, memory and disks, and database stats

It runs in development and as an installed NixOS service. The Phase 1 exit test (the loop works, survives a server restart and resumes in the right harness) passed once by hand in development on 2026-12-08, and has not been recorded as run on an installed service.

The first part of Phase 2 (everyday use) is built too:

- The vault, a directory for everything worth keeping, with atomic writes and one writer per folder
- `named` workspaces, which live in the vault so that a later task finds the files an earlier one left, and `none` workspaces for tasks that keep no files. `promote_workspace` turns a finished task's scratch area into a named workspace
- An artefact store in the vault: what a task names as artefacts when it completes is copied there, and `list_artefacts` shows it
- Schedules: files in the vault that the server reads, checks and fires. Joseph makes them from what you say ("every weekday at 07:30"), in the time zone your browser reports, and a schedule keeps its zone through daylight-saving changes. A page in the app lists them
- Memory: what Joseph learns about you and about each repository, one Markdown file per fact in the vault, given to Joseph at the start of each conversation and, for a repository, to the tasks that work on it. Workers can suggest entries when they finish. The Memory page lists, edits and deletes them, and imports a Claude Code memory folder
- A history of every conversation with Joseph. A reset ends the conversation in use and keeps it; the History overlay lists and searches them, a reader shows each one, and Joseph is told which conversation came before its own and can read and search them all with its tools
- Widgets (phases 1 to 4 of [their plan](docs/widgets-plan.md), with pictures, bars from a list and tabs; issue [#104](https://github.com/garth/joseph/issues/104) has the design): cards that Joseph builds from a fixed set of parts, with figures, bars, dials, statuses, times, Markdown, sparklines, charts and pictures. They are files in the vault, shown in an overlay that a header button opens, with a dot on the button while a change has not been seen. Tasks ask Joseph for changes, and a widget can name the schedule that feeds it, whose tasks then update its figures without asking. Joseph hears when a widget's figures go stale. You arrange, hide and delete them in the overlay, or ask Joseph to. Input from a widget comes in later phases

Dictation is built too, and is off unless the host turns it on: a microphone in the message box, speech to text on the server with Whisper, best on a GPU, live text while you speak, and a pass that puts misheard names right. [docs/dictation.md](docs/dictation.md) has how it works and the hardware it needs.

The rest of Phase 2 is not built: the `ops` session, messaging between sessions, inbox events, digests, the approvals UI and `ask_user`. The next section describes the design as a whole, including those parts. See [MVP scope and roadmap](docs/design-spec.md#mvp-scope-and-roadmap) for the later phases.

## How it fits together

- **Sessions** are the unit of everything. Joseph's conversation with you, each worker task and long-running sessions such as `ops` share one model: an append-only, numbered event stream plus an input queue, owned by the server.
- **Clients** (web app, phone, voice, agents over MCP) attach to sessions, replay from a sequence number and send input. They hold no state.
- **Joseph**, the agent, has no shell, file or browser tools. It can only start, message, inspect and cancel sessions, so all work is delegated. Its policy lives in an AGENTS.md whose YAML front matter the server enforces.
- **Workers** run on the host as the user the server runs as, behind a small harness adapter, and report back through the same MCP server.
- **Workspaces** (`repo`, `scratch`, `named`, `none`) are separate from sessions; outputs worth keeping go to the vault.

## Tech stack

Elixir/OTP and Phoenix: one GenServer per session, Phoenix.PubSub for fan-out, Ecto with SQLite (WAL mode) for persistence, LiveView for the web UI, tmux for worker terminals and ghostty-web to show them in the browser. NixOS is the reference host.

## Development

Requirements: Elixir 1.15 or later with Erlang/OTP, SQLite, tmux and git. Running real workers also needs Claude Code, logged in, or Codex for tasks in the `codex` harness, or GitHub Copilot CLI, signed in, for tasks in the `copilot` harness.

```sh
mix setup          # fetch deps, create and migrate the database, build assets
mix phx.server     # start the app at http://localhost:4000
bin/joseph login   # print a login link for your browser
mix test           # run the tests
mix precommit      # compile with warnings as errors, unlock unused deps, format, test
nix build .#joseph # build the release with Nix
```

The development database is `joseph_dev.db` in the project root and is ignored by git. `mix phx.server` starts Joseph's agent, which is a real Claude Code session unless the settings or the policy choose Codex or Copilot; `JOSEPH_COORDINATOR=0` turns that off. After changing dependencies, update the `hash` in `nix/package.nix`.

## Licence and contributions

Joseph is source-available under the [PolyForm Noncommercial 1.0.0](LICENSE.md) licence; see [NOTICE](NOTICE) for the copyright notice. Contributors sign a short [contributor licence agreement](CLA.md), checked on each pull request. [CONTRIBUTING.md](CONTRIBUTING.md) explains how.
