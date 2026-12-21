# Joseph

Joseph is a self-hosted system with one agent you talk to, which is called Joseph too. Joseph delegates all real work to separate worker sessions, tracks them, and reports back with summaries. The design is agent-agnostic: any MCP-capable agent can be Joseph, and any supported harness can run a worker. Four harnesses are built: Claude Code, OpenAI's Codex CLI, GitHub Copilot CLI and OpenCode.

[docs/setup.md](docs/setup.md) covers installing and running it, [docs/using.md](docs/using.md) what you do in the web app, and [docs/configuration.md](docs/configuration.md) its settings. The full design is in [docs/design-spec.md](docs/design-spec.md), and [docs/README.md](docs/README.md) lists every document.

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
    <td width="33%"><img src="docs/screenshots/phone-menu.webp" alt="The menu on a phone, slid in from the left, with Home, Server status, Schedules with the schedule that runs next, Workspaces, Memory, History and Settings"></td>
  </tr>
</table>

*On a phone, as an installed web app or in the Android app. The app follows the device's light or dark setting. The task list opens as a sheet over the conversation, and the menu button in the header opens the menu: Home, Server status, and the Schedules, Workspaces, Memory, History and Settings overlays.*

![The schedules overlay open on the weekly dependency check, with its timing, repository, settings and brief](docs/screenshots/schedules.webp)

*Schedules. Joseph makes them from what you say, and changes them when you ask. The clock in the header lists them with each one's timing in words ("Every weekday at 07:30") and when it fires next, and a schedule opens to show the repository it works in, how its task runs and the whole brief it starts with.*

![The memory overlay showing one thing Joseph has learnt](docs/screenshots/memory.webp)

*Memory. What Joseph has learnt about you and your repositories is kept in the vault as one Markdown file per fact. The light bulb in the header opens them over any page, to read, edit or delete.*

![The widgets overlay over the dashboard: a fitness tracker with today's calories, weight against a dashed target trend and a status, two weeks of calories as bars, the website's CI and a countdown to a holiday](docs/screenshots/widgets.webp)

*Widgets. Ask Joseph for a card that keeps a figure in view, and it builds one from a fixed set of parts: figures, bars, statuses, times, Markdown, charts and pictures. Tasks and schedules keep the figures up to date. The button in the header opens them on any page and shows a dot while something has changed since you last looked.*

<table>
  <tr>
    <td width="70%"><img src="docs/screenshots/history-conversation.webp" alt="An earlier conversation in the history reader, read-only, with Joseph's question and the answer the user chose"></td>
    <td width="30%"><img src="docs/screenshots/phone-history.webp" alt="The History overlay on a phone, in the dark theme, as a sheet over the conversation: a search box and three conversations with how each ended"></td>
  </tr>
</table>

*History. Resetting the conversation starts a new one and keeps the old one. The History overlay lists them all and searches their messages, the reader shows each one as it was, and Joseph can read them with its own tools after a reset.*

## What it does

- You talk to Joseph, and Joseph starts a task for each piece of work, follows it and reports back. It can answer with an emoji, offer answers to tap, and take a reply to one particular message. Messages and tasks are filed and coloured by topic, and the conversation can be filtered by topic or by task ([using.md](docs/using.md#tell-joseph-what-to-do)).
- The task list is grouped by status and can be searched. Each task has a page with its live terminal, shared by every browser that has it open, its log and its files, and its card carries progress notes, the time it has run and a link to its pull request. Archived tasks keep their files for a number of days you choose.
- Claude Code, OpenAI's Codex CLI, GitHub Copilot CLI and OpenCode run tasks, and any of them can be Joseph. OpenCode runs the models of whichever providers it is signed in to. You choose the harness, model and effort for one task in conversation, as defaults in the settings, or as rules in `AGENTS.md`. A panel in the header shows how much of each plan's allowance is used ([harnesses.md](docs/harnesses.md)).
- `AGENTS.md` says how work is delegated: the server enforces its front matter in code, and its text guides Joseph ([configuration.md](docs/configuration.md#delegation-policy-agentsmd)).
- In a repository, a task works in a git worktree on a branch of its own and ends with a pull request. In a repository you set to `direct` it works on the default branch in the listed checkout itself, which the server checks and fast-forwards first. The server does not complete a task whose work is not committed and pushed ([configuration.md](docs/configuration.md#work-on-a-repository)).
- You attach files to a message, and a task puts out what you should open: pictures show in the conversation, and a Markdown document opens in a reader. What a task hands in is kept in an artefact store.
- Joseph makes schedules from what you say ("every weekday at 07:30"), in your time zone, as files in the vault ([using.md](docs/using.md#schedules)).
- What Joseph learns about you and about each repository is kept as one Markdown file per fact, which you can read, edit and delete.
- A reset keeps the old conversation. You can list, search and read them all, and so can Joseph, through copies with secrets masked.
- Widgets are cards that Joseph builds from a fixed set of parts and that tasks and schedules keep up to date.
- The workspaces overlay lists every repository, worktree, named workspace and scratch area with its size. With the editor turned on, any of them opens in VS Code in the browser, behind the app's login ([using.md](docs/using.md#the-editor)).
- With dictation turned on, the message box has a microphone and speech is turned into text on the server ([dictation.md](docs/dictation.md)).
- On a phone it is an installable web app with Web Push notifications, which are held back while you are using the app on any device, or an Android app that wraps the web app ([android.md](docs/android.md)).
- It is installed with a NixOS module (`services.joseph`). You log in with a link from the terminal or a password, `/health` answers a monitor, and LiveDashboard is behind the login. A restart of the service leaves the agents running ([setup.md](docs/setup.md)).

## Status

Pre-MVP, and in daily use on its own development: work on this repository is done by tasks that Joseph starts from a brief and reports on, each on a task branch with a pull request.

Phase 1 (the core loop) is built, and so is part of Phase 2 (everyday use): the vault, schedules, memory, history and widgets. Not built yet: the `ops` session, messaging between sessions, inbox events, digests, the approvals UI and `ask_user`. [MVP scope and roadmap](docs/design-spec.md#mvp-scope-and-roadmap) in the design spec is kept up to date with what is built, and [docs/upgrading.md](docs/upgrading.md) says what each update changed. The next section describes the design as a whole, including the parts that are not built.

## How it fits together

- **Sessions** are the unit of everything. Joseph's conversation with you, each worker task and long-running sessions such as `ops` share one model: an append-only, numbered event stream plus an input queue, owned by the server.
- **Clients** (web app, phone, voice, agents over MCP) attach to sessions, replay from a sequence number and send input. They hold no state.
- **Joseph**, the agent, has no shell, file or browser tools. It can only start, message, inspect and cancel sessions, so all work is delegated. Its policy lives in an AGENTS.md whose YAML front matter the server enforces.
- **Workers** run on the host as the user the server runs as, behind a small harness adapter, and report back through the same MCP server.
- **Workspaces** (`repo`, `scratch`, `named`, `none`) are separate from sessions; outputs worth keeping go to the vault.

## Tech stack

Elixir/OTP and Phoenix: one GenServer per session, Phoenix.PubSub for fan-out, Ecto with SQLite (WAL mode) for persistence, LiveView for the web UI, tmux for worker terminals and ghostty-web to show them in the browser. NixOS is the reference host.

## Development

Requirements: Elixir 1.15 or later with Erlang/OTP, SQLite, tmux and git. Running real workers also needs Claude Code, logged in, or Codex for tasks in the `codex` harness, or GitHub Copilot CLI, signed in, for tasks in the `copilot` harness, or OpenCode, signed in to a model provider with `opencode auth login`, for tasks in the `opencode` harness.

```sh
mix setup          # fetch deps, create and migrate the database, build assets
mix phx.server     # start the app at http://localhost:4000
bin/joseph login   # print a login link for your browser
mix test           # run the tests
mix precommit      # compile with warnings as errors, unlock unused deps, format, test
nix build .#joseph # build the release with Nix
```

The development database is `joseph_dev.db` in the project root and is ignored by git. `mix phx.server` starts Joseph's agent, which is a real Claude Code session unless the settings or the policy choose Codex, Copilot or OpenCode; `JOSEPH_COORDINATOR=0` turns that off. After changing dependencies, update the `hash` in `nix/package.nix`.

## Sponsors

Joseph's primary sponsor is [NordStack](https://nordstack.co.uk).

## Licence and contributions

Joseph is source-available under the [PolyForm Noncommercial 1.0.0](LICENSE.md) licence; see [NOTICE](NOTICE) for the copyright notice. Contributors sign a short [contributor licence agreement](CLA.md), checked on each pull request. [CONTRIBUTING.md](CONTRIBUTING.md) explains how.
