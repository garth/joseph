# Joseph: design spec

Dec 7, 2026 · @Garth

## Overview

Joseph is a self-hosted system with one agent the user talks to. That agent is called Joseph too. Joseph delegates all real work to separate sessions, tracks them, and reports back with summaries. The design is agent-agnostic: any MCP-capable agent can be Joseph, and any supported harness can run a worker.

**Names.** In this document *Joseph* is the agent the user talks to, except where the word plainly names the product, as in installing it or its licence. The program that runs is *the server*, and what it shows in a browser is *the web app*. A *task* is a piece of work Joseph hands out, a *worker* is the agent that does it, and a *session* is one agent's conversation with its log and terminal: each task is a session and so is Joseph's own. The agent was first called the coordinator, and identifiers keep that word: the session kind `coordinator`, the `coordinator:` section of the policy, the module `Joseph.Coordinator`, the variable `JOSEPH_COORDINATOR`. Each of them names Joseph.

**What is built.** This document describes the whole design. Parts that are not built yet are marked *planned*, and [MVP scope and roadmap](#mvp-scope-and-roadmap) says where each phase stands. Joseph is now developed in Joseph: work on its repository is done by tasks that Joseph starts from a brief and reports on, each on a task branch with a pull request that is then merged, as pull requests #8 to #17 were on 2026-12-09.

**Goals**

- One conversation partner (text, voice, any device) that delegates, tracks and summarises.
- Workers that behave like persistent terminal sessions: started, resumed, attached to and archived reliably.
- Delegation behaviour configured in AGENTS.md and enforced by the server, not left to prompting alone.
- The whole system, host included, versioned as code and manageable by Joseph itself.

**Scope.** Joseph is source-available under the PolyForm Noncommercial 1.0.0 licence at [github.com/garth/joseph](https://github.com/garth/joseph), and runs entirely on a single machine. Network security, file sync and backups are left to the user; the server only needs configurable locations on disk and a configurable listen address.

**Contributions.** Contributors sign a short contributor licence agreement (CLA), checked on each pull request by a CLA bot. In it they confirm they have the right to submit their work, and grant the maintainer a perpetual, irrevocable licence to use, modify, sublicense and relicense it, including commercially. Contributors keep their copyright; everyone else receives contributions under the project's licence. Exceptions are agreed case by case. CONTRIBUTING.md explains this.

## Design principles

1. **Delegation by construction.** Joseph has no shell, file or browser tools. It can only start, message, inspect and cancel sessions, so all work is delegated.
2. **The server owns state.** Sessions, terminals, queues and history live on the server. Clients only attach, detach and send input.
3. **Rules in code, judgement in prompts.** AGENTS.md guides Joseph; limits, routing and permissions are enforced by the server.
4. **Agent-agnostic.** Joseph and the workers are interchangeable harnesses behind one MCP interface.
5. **Everything is an event.** Every session is an append-only, numbered event stream that any number of clients can follow and replay.
6. **Everything is versioned.** Host, service and runtime configuration live in git; every change records its reason and origin.
7. **One voice to the user.** Only Joseph contacts the user; other sessions and schedules go through it.
8. **Provenance over trust.** Instructions found in emails, files, web pages or task output can be suggested, never applied, without the user.

## Architecture

&#91;embedded content: Joseph architecture · clients, server, workers, storage\]

Clients attach to sessions through one gateway; Joseph only starts, messages and reads worker sessions, and workers report back through the same MCP server. Push notifications are outbound only.

## Sessions and multi-client access

A session is the unit of everything: Joseph's conversation with the user, each worker task and long-running sessions such as `ops` are all sessions with the same model.

**Event log.** Each session has an append-only log of numbered events: messages, tool calls, status changes, terminal output, approvals and decisions. Clients subscribe from a sequence number; a reconnecting client sends the last number it saw and replays from there. Sessions are archived, never deleted.

**Input queue.** Any client, schedule or session can send input. Each message is tagged with sender and device and queued; the agent processes one turn at a time, so concurrent input never corrupts a session.

**Delivery.** An input's state says how far it has got. `queued`: accepted, and not yet with the agent. `delivered`: the agent has it. An agent that is waiting gets the next input at once. What happens to input for an agent in the middle of a turn depends on the harness. One that can take a message while it works (Claude Code and Codex) is given it straight away, to read at its next step, and the input is `sent`: nothing tells the server when the agent reads it, so it becomes `delivered` when the turn ends. Any other harness keeps the input `queued` until the turn ends. Input also stays `queued` while the agent is showing a permission prompt or another dialog, and the server tries again every few seconds. A repeat of a send with the same idempotency key sends nothing and returns the input as it stands.

**No input is dropped in silence.** A task usually does its whole brief in one turn and ends that turn with `complete_task`, so input that waited for the end of the turn would never arrive. The server therefore refuses `complete_task` while the task has input that is `queued` or `sent`. The refusal carries those inputs to the agent in full, which needs nothing from the harness, and marks them `delivered`; the agent deals with them and completes again. A refusal is logged as `completion_refused`. A task that fails (by `fail_task`, or because its agent has gone) cannot be shown anything, so its unread inputs become `undelivered`, and one that is cancelled has them `cancelled`. In both cases the session upstream of the task gets an `input_undelivered` report that names each input and its sender, unless that session is the one that cancelled the task. After a server restart that finds the agent gone, `sent` inputs go back to `queued` and are given to the agent again when it is resumed.

**Attach model.**

- Any number of clients attach to any session at once: the web app, a phone, Claude Code or Codex over MCP, voice.
- Terminal access is tmux-style multi-attach with an optional *take control* lock: one client types, others watch. The server tells every client how many are attached, and the web app shows the lock only while there is more than one; a client on its own types and sets the pane's size with nothing to press. When the clients come down to one, the server lets the lock go.
- Copy and paste go through the server. A program that uses the mouse, as Claude Code does, selects and copies on the host, into a tmux paste buffer or with an OSC 52 sequence. The server sets tmux's `set-clipboard` to `on`, so both end up as a paste buffer, and tmux reports each new buffer to the control-mode client. The server reads the buffer and sends the text (1 MB at most) to the attached clients, which write it to the browser's clipboard, or hold it for the Copy button when the browser refuses. A paste is a message from the client with the text. The server asks tmux whether the pane has bracketed paste on, wraps the text in the marks if so, removes any end mark inside it and types it. No message or escape sequence asks a client for its clipboard, so a program can write to the user's clipboard and cannot read it. A watcher without control receives copies and cannot paste.
- Presence records which device has which page open, whether it is on screen and when it was last used. The server uses it to send no notification while the user is using any page, and to hold one back from a device that already shows the news. *Planned:* Joseph uses it to choose how and when to reach the user.

**Coordination rules.**

- Approvals: the first answer from an authenticated client wins; other clients see it as resolved. So far the only approvals are answers to permission requests.
- Sends, cancels and archives carry idempotency keys, so retries and stale clients are harmless.
- Clients connect *to* Joseph's session; they never act as Joseph themselves. One brain, many windows.

**Resume.** The registry stores each session's harness, native session ID and workspace. A session is only ever resumed in the harness that started it.

**A lost agent.** The server checks every few seconds that the agent of a session in a turn is still running. If it has gone, the session fails and its parent is told, since the turn would otherwise never end. The parent is also told which inputs the agent never took. An agent that has gone while the session is idle is resumed when the next input arrives.

**A worker that stops without a report.** A worker's turn is meant to end with `request_input`, `complete_task` or `fail_task`. An agent sometimes ends one with plain text instead, a question for example, and nobody reads its terminal. So when a worker's turn ends in none of the three and no input is waiting for it, the server acts. The first time, it sends the worker a message of its own that tells it to use the tools. A reminder was chosen over an immediate report because it usually ends well with no work for anyone else: the worker asks its question through `request_input` or completes, and the session shows the right status. If the next turn ends the same way, the session upstream gets a `stopped_without_report` report. It carries `last_message`, the last thing the worker wrote, `earlier_message`, what it wrote before the reminder if that differed, and `times`, how often this task has been reported so. The worker stays `idle`, marked with `attention: stopped_without_report`, until a message reaches it. Joseph's instructions tell it to pass a question on to the user, or to tell the worker to carry on or to complete, and to turn to the user once `times` reaches 3.

Each message that someone other than the server sends the worker allows one reminder and one report. Further stops before the next such message are only written to the log, so a worker that keeps stopping is not reminded for ever and cannot flood Joseph. The log has a `stopped_without_report` event for each stop, whose `action` is `reminded`, `reported` or `noted`. The server waits two seconds after the turn ends before it decides (`config :joseph, :unreported_stop_grace`), because a reply typed in while a turn was ending starts the next turn at once. The last message comes from the harness: Claude Code's `Stop` hook gives it as `last_assistant_message`, and at most the last 4,000 characters are kept. Only workers are treated this way. A long-running session has no task to complete, and Joseph's own plain replies are already passed to the user.

**A turn that fails.** A turn can end in an error, most often one from the model's API: a rate limit, an overloaded server, a problem with the account. Claude Code then runs its `StopFailure` hook in place of `Stop`, and the adapter signals `turn_failed`. The session goes `idle` with `attention: turn_failed`, a `turn_failed` event is written, and the session upstream gets a `turn_failed` report at once with `error` (Claude Code's name for the kind of error, such as `rate_limit` or `server_error`), `message` (the text it showed) and `times`. The worker is sent no reminder, because a reminder starts another turn, which may fail the same way. The same limit holds as for a stop without a report: one report for each message that someone other than the server sent, and later failures are written to the log with the `action` `noted`. Joseph's instructions tell it to send the task on once when the error looks passing, and to go to the user when it concerns the account or the model, or when `times` reaches 3. A message waiting for the worker is still handed over. When Joseph's own turn fails, the error text is shown to the user as its reply.

**An agent waiting at a prompt.** Nobody sits at an agent's terminal, so a dialog there waits for ever. Three things keep a worker from one, in this order.

- Workers are launched without the tools that put up a dialog. For Claude Code these are `AskUserQuestion`, `EnterPlanMode` and `ExitPlanMode`, named in `--disallowedTools`, which takes a bare tool name out of the agent's context. A `PreToolUse` hook refuses a call to one all the same, with a reason that sends the agent to `request_input`. A question therefore has one route, the one Joseph and the user can see. Joseph needs neither measure: in Claude Code it is launched with `--tools ""` and has none of Claude Code's own tools.
- A permission prompt goes to the server through the `PermissionRequest` hook and is answered in the web app (see Rules below). The session shows `waiting_input` and the user gets a notification.
- Any prompt that still appears is reported. Claude Code runs its `Notification` hook with a `notification_type` when it has waited a few seconds for a person. For `permission_prompt`, `elicitation_dialog`, `elicitation_url_dialog` and `agent_needs_input`, while the session is in a turn and has no permission request open in the server, the session is marked `attention: blocked`, a `blocked` event is written and the session upstream gets a `task_blocked` report with `kind`, `message` (what Claude Code said) and `screen` (the last 40 lines on the agent's screen). This is the case of a permission prompt whose hook failed, or a form put up by an MCP server. A harness with no such notification can read its screen instead (`screen_waiting`, Codex's): the server asks on its regular check, and a prompt seen on two checks in a row is taken the same way. It is reported once in a turn for each kind. Joseph cannot answer such a prompt, so it tells the user, who answers in the terminal on the task's page. The mark stays until the turn ends.

**Start, end and elapsed time.** A session row holds `started_at`, the moment the session left `queued` for `starting`, and `ended_at`, the moment it became `completed`, `failed` or `cancelled`. Both are written with the `status_changed` event, in the same transaction, and never change afterwards: archiving leaves them alone. A session that closed in the queue has an end and no start. Elapsed time is time on the clock from the start to the end, or to now while the session is open, so time spent in `waiting_input` or `idle` counts. It answers "how long ago did I ask for this", and the time spent working would need the events. The task list shows the elapsed time and the start on each card, and the session page writes out the start, the end, the total and any wait in the queue longer than five seconds. The server sends the instants in UTC and the browser counts on from them by itself, each second in the first minute and each minute after that, so the server sends nothing for a tick. `list_tasks` and `get_task` return `started_at`, `ended_at` and `duration_seconds`.

**A stalled turn.** A session can show `running` while nothing happens: the agent sits at a prompt nothing answers, a message was typed in and never submitted, or the turn ended in a way the harness does not signal. Claude Code runs no hook at all when a turn is interrupted. The check that looks for a lost agent therefore also looks for a stall. When a session in a turn has written no event for ten minutes (`config :joseph, :stall_after`), the server asks the harness when the agent's terminal last showed anything new. Claude Code redraws while it works, so for it this is the time tmux last saw the window change. If that is ten minutes old too, the session is marked `attention: stalled`, a `stalled` event is written and the session upstream gets a `task_stalled` report, once in a turn. The report carries `screen`, the last lines on the agent's screen, so a prompt it is stuck at can be read. That is how a session held at Claude Code's question about trusting a folder comes to light: no hook runs there, and the adapter marks the folder as trusted before each launch so that the question should not come up. The mark goes when the terminal moves again (`stall_over`) or the status changes. The server cancels nothing; Joseph tells the user, who can look at the terminal. `list_tasks` and `get_task` return `attention` and `last_activity_at`, the later of the session's last event and, in a turn, its last terminal output. The web app shows a session with `attention` set in the colour of one that waits for input, counts it among the tasks that wait for someone, and on the session's page shows what a stopped worker wrote last.

**Progress notes.** A worker says how its task is getting on with `report_progress`, which writes a `progress` event on the worker's own log. Where a note goes was decided as follows, for issue #27. The user can overrule any of these.

- *Where it shows.* The web app shows the latest note of an open task on its card on the dashboard, cut to two lines, and in full at the top of the task's page. Both change as notes arrive, and no agent is involved. An important note has a flag on the card, at the top of the page and in its entry in the page's log. A closed task shows none, because its report says more. The dashboard reads the notes of a page of cards in one query (`Joseph.Sessions.latest_progress/1`).
- *Which notes reach Joseph.* At the default level, only the ones the worker marks with `important: true`: a change of scope or approach, a blocker worked round, a risk, or a decision the user might want to overrule. Such a note goes upstream at once as a `task_progress` report, by the path of the other reports and with an idempotency key of its own (`task_progress:<session id>:<seq>`), so each important note is one report. A routine note costs Joseph no turn: it is sent to nobody, unless the user chose to hear all of them, and then only in batches (below). The worker decides what is important, which is a judgement and so sits in its instructions; the server only routes by the flag.
- *What Joseph does with one.* Its instructions tell it to pass the note on to the user in one or two lines when it tells of something the user could still overrule, to stay quiet when a routine step was marked by mistake, and to send the task nothing, since the task has not stopped. The note changes neither the task's status nor its `attention`.
- *What workers are told.* To write a note at the start if the plan differs from the brief, at each milestone, before a long step and when they work round a blocker; that the user sees the latest note on the card and the page; that `request_input` is the tool when they need an answer; and that the server reminds them once if they work long with no note, which they answer with a note before carrying on.

- *A long task with no notes.* A task can work steadily for an hour and never call `report_progress`. `task_stalled` does not fire for it, because its terminal keeps moving. Three things cover it, each only if the one before has not:
  1. The card and the page show a muted line, "No progress note for 25 min", for a task in a turn whose latest note, or the start of the turn when it has none, is older than `config :joseph, :progress_reminder_after` (15 minutes). The browser counts on from the time the server gave (the `NoteAge` hook), so nothing is pushed as it ticks.
  2. After that same wait the server sends the worker one short reminder to call `report_progress` with where the work stands (`Joseph.Sessions.Server.progress_nudge/0`), and writes a `progress_reminded` event. It goes in the way any message typed in during a turn does (`interject/2`), so it does not end the turn. It is never a message the worker has to read before it may complete, and one still waiting to be typed in when the turn ends is cancelled, so that it starts no turn. A harness that cannot take a message during a turn is not sent one: the reminder is only written down (`sent: false`) and step 3 follows it in the same way.
  3. When a spell that began with a reminder has gone on for `:no_progress_report_after` (15 minutes) with no note, the session upstream gets a `task_no_progress` report by `notify_upstream`, with the idempotency key `task_no_progress:<session id>:<reminder seq>`, and a `no_progress` event is written. It carries `quiet_since`, `minutes`, `reminded_at` and `last_note`. A task gets one at most in `:no_progress_report_every` (60 minutes). Joseph looks with `get_task` or `read_task_log` and gives the user one line.

  A spell without news counts from the latest of: the start of the turn, the last note, the last reminder, the last `no_progress` report and the last `stall_over`. Between reminders there is always at least the full wait. None of this runs for a session that is not `running` (so not while it waits for input or is idle), that has a permission request open, or that has `attention` set (so not while it is marked `blocked` or `stalled`).

  *The rule that separates it from a stall.* `task_stalled` means no sign of life: no event and no terminal output for `stall_after`. `task_no_progress` means busy but silent. So neither the reminder nor the report is sent unless the session has shown a sign of life (an event of its own or terminal output) within `stall_after`; a spell that has a `stalled` event in it is passed over; and the server's own events (the reminder, the report) do not count as signs of life, for either check. A quiet spell therefore gets one of the two reports and never both. `test/joseph/progress_watch_test.exs` covers this.
- *How much the user hears.* The settings page has **Progress of tasks** beside the model and effort, kept as the `progress` row in `preferences` (`Joseph.Preferences.progress/0`). It is read each time, so a change applies at once.
  - `off`: Joseph gets no `task_progress`, `task_progress_batch` or `task_no_progress` report. Notes still show on the card and page, and workers are still reminded, since the card shows what they write.
  - `important`, the default: important notes go at once as `task_progress`, and a long silent task as `task_no_progress`.
  - `all`: as `important`, and routine notes go too, batched. The session server sends whatever routine notes have come since the last batch as one `task_progress_batch` report, at most once in `:progress_batch_every` (5 minutes) for a task, with up to ten notes (`left_out` counts the rest) and the key `task_progress_batch:<session id>:<last note seq>`. A `progress_relayed` event marks each batch. Joseph gives one short line, or nothing if the notes add nothing.
- *One task's own level.* `start_task` takes `progress` (`off`, `important` or `all`), which is kept on the session row and comes before the setting for that task. `list_tasks` and `get_task` give it as `progress`, or `default` for a task that follows the setting. A request that joins a running session leaves that session's level as it was. Schedules do not take it yet: a task a schedule starts follows the setting, and a schedule has a `report` key of its own for the planned digests.
- *Push notifications.* None was added for progress. An important note or a report of no progress reaches the user through Joseph's `notify_user`, which already sends a push.
- *The planned interrupt rules.* `task_progress` and the reports above are a mechanism of their own until the `interrupts` rules, digests and inbox below are built. They would then map onto them as follows: an important note (`task_progress`) and `task_no_progress` in `always`, routine notes (`task_progress_batch`) in `digest`, and the progress level becoming the default for those rules, with a task's own `progress` as an override.

## Authentication and devices

There is one user. Every page of the web app needs a logged-in browser, which the server calls a device. There are two ways to log in.

- **A link from the terminal.** Running `joseph login` on the machine the server runs on prints a QR code to scan with a phone, and the same address as text to paste into a desktop browser. Being able to run the command shows that the person can log in to that machine. The link works once and for five minutes. Opening it shows a confirmation button, and only pressing the button uses the link, so a program that fetches the address to preview it does not spend it. `joseph login <address>` puts a different address in the link, for when browsers reach the app by a name the server is not configured with.

  The command also prints a short code of eight characters, which is the same login in a form that can be typed into the login page. An installed app needs it: a phone keeps an installed app's cookies apart from its browser's, so a link opened in the browser does not log the app in. Using the link spends the code and using the code spends the link. Wrong codes are counted with wrong passwords and slowed down in the same way. The whole link can be pasted into the code box instead of the code; it is not counted and is not held off, because its token is 256 random bits and the link's own page takes it the same way. Only an input that is exactly one link counts as a link (an address or a bare path ending in `/login/link/` and a token of 43 characters, with white space around it). Anything else is taken as a code and counted.
- **An optional password.** There is none until the user sets one in their settings, so that they can log in later without the terminal. It has at least 10 characters and is stored as a salted PBKDF2 hash. After five wrong passwords in a row nobody can try again for 30 seconds, and each further wrong one doubles the wait, up to an hour. Wrong codes count with them, and so does a wrong current password on the settings page, so a stolen session cannot guess the password faster than the login page allows. Each try is counted before its secret is checked, so guesses sent together cannot get past the limit, and a try whose check fails or never ends stays counted. A link from `joseph login`, opened or pasted, still logs in while a wait runs. If the server cannot count a try in time, it refuses it unchecked and asks the user to try again shortly.

A device holds a random token in its session cookie and the server keeps only the token's hash. The settings page lists the devices and can log any of them out, which also closes its open pages. A device that logged in with a link may set, change or remove the password without giving it; a device that logged in with the password has to give it again. Every action a device takes (a message, a cancel, an answer to a permission request) is recorded with the device's ID.

`joseph login` talks to the server's Unix socket, which only the user the server runs as can open. The server refuses the request to an agent's own session. A worker has that user's shell and could still run the command; Joseph has no shell and cannot.

## Notifications

The user is notified when Joseph says something to them and when an agent is waiting for their decision on a permission request. Everything else reaches them through Joseph.

Notifications are Web Push messages. Each device turns them on for itself in the settings, which gives the server an address at the browser maker's push service and keys to encrypt for that browser; the push service sees who a message is for and nothing of what it says. The server identifies itself with a key pair it makes on first use and a contact address (`JOSEPH_PUSH_CONTACT`). Pressing a notification opens the page it is about.

Each open page tells the server which device it belongs to, what it shows, whether it is on screen, and how long ago the user last touched it (Phoenix.Presence, fed by the `Visibility` and `Activity` hooks). A page is *in use* while it is connected, on screen (`document.visibilityState` is `visible`) and was touched (a pointer, a key, a touch, the wheel, or the page coming into view) within the idle window, `config :joseph, :idle_window`, two minutes by default (`JOSEPH_IDLE_WINDOW`, in seconds). Focus is not needed: a desktop window that is visible and recently used counts even when another window has the focus. Scrolling alone does not count, since the conversation scrolls itself as messages arrive. The browser reports when the page connects, is shown or hidden, or goes (`pagehide`), and while it is being used at most once every 25 seconds. The server ages the last report itself, so a page whose browser was killed or lost its network stops counting once its window runs out, or sooner, when its LiveView process ends.

The user is present while any page on any device is in use, whichever page it is. While they are present no device is sent anything; the check is made when the event arrives. What is held back is kept by the notifier, and when the last page in use stops counting, the user gets one catch-up notification: the messages from Joseph that arrived while no page in use showed the conversation, and the permission requests still open at that moment. One item is sent as it would have been; several are summed up in one notification that opens the dashboard. What is held back is kept in memory and is lost if the server restarts. When it is not known whether the user is present (Presence cannot be read), the notification is sent.

While the user is away, a device that has the news on screen already is still not sent the notification: the dashboard for something Joseph said, and the dashboard or the session's page for a permission request. The user's other devices are notified.

The web app is installable: it ships a manifest, icons and a service worker, which shows the notifications. Browsers only offer push to a page loaded over HTTPS or from `localhost`, and an iPhone or iPad only offers it to the installed app.

## Web app

Every page needs a logged-in device, except the login page.

| Address | Page |
| --- | --- |
| `/` | The dashboard: the conversation with Joseph, open permission requests and the task list |
| `/sessions/<id>` | One session: its terminal, its log, its files, a box to send it a message, and Cancel and Archive. Joseph's own session has a page too |
| `/history` | Every conversation with Joseph, newest first, twenty to a page (`?page=`), and a search of their messages (`?q=`). See [Conversation history](#conversation-history) |
| `/history/<number>` | One conversation, read-only. `?at=<seq>` scrolls to a message |
| `/schedules` | The schedules, with a button to pause each and a way to change its zone |
| `/usage` | Leads to `/` with the usage panel open (`?usage=1`). The panel itself is on every page: see Plan usage below |
| `/settings` | Notifications for the device, the password, the harness, model and effort for Joseph and for tasks, how much Joseph hears of tasks' progress, and the logged-in devices |
| `/login` | Login by link, code or password |
| `/files/<session id>/<path>` | A file from a task's files area |
| `/uploads/<attachment id>/<name>` | A file the user attached to a message |
| `/dashboard/live` | Phoenix LiveDashboard with the metrics in `JosephWeb.Telemetry`, OS Data from `os_mon` and Ecto Stats from `ecto_sqlite3_extras`, read-only: no killing processes, no request logger, no environment variables. The settings page ends with a link to it |
| `/health` | The health check, which is outside the router and needs no login |

From the `sm` width up, the header on every page links to `/history` and `/schedules` (below that width the menu has the links). The link also shows the next run of a schedule that is not paused: the schedule's name, and below it how long until it runs. The header also shows the host's CPU and memory use as two small meters that link to LiveDashboard's OS Data page; one process samples them every five seconds and broadcasts each sample.

Below the `sm` width the header keeps only a menu button, the Joseph icon (a link to `/` named "Joseph, back to conversation"), the CPU and memory meters, the usage button and the page's own buttons (the dashboard's tasks button). The menu button opens a drawer that slides in from the left over a blurred scrim. It is a modal dialog that holds the focus while it is open and gives it back to the menu button when it closes, and it links to every page that needs nothing in its address: Home, History, Schedules (with the next run and its countdown, from the same live data as the header's link), Memory, Settings and Server status (LiveDashboard). The page it is on is marked as current. A tap on the scrim, Esc, the close button or a link closes it, and so does growing the window to `sm` or wider. While it is open the page behind it does not scroll. Below 336 px the meters drop their CPU and Mem labels and shrink, so the header fits at 320 px and still holds at 280 px.

- The task list is newest first and twenty to a page, with the page in the address (`?page=2`, and `archived=1` to include archived tasks). A task that waits for someone and is not on the page shown is listed above it. A new task joins the first page at once; any other page stays as it is and offers the new ones.
- The task list has a search (`search=` in the address, alongside `page` and `archived`). It is done in the database across all tasks: every word of the text has to be in the task's name, its workspace's repository or branch, or a named workspace's name, case aside, with LIKE wildcards in the text taken as plain characters. Status is not searched, since its words are common enough to flood a search for a name. The search respects the archived setting, pages within its results, starts again at the first page when the text changes, and filters the waiting tasks shown above the page too.
- A click on a task card filters the conversation to Joseph's messages whose `tasks` includes the task (see [Projects and their colours](#joseph-and-the-delegation-policy) for how a message comes to name tasks), and a second click clears it. The user's own messages are left out, because no record ties them to a task, and so is a reaction Joseph put on one of them. The filter is in the address as `?task=<id>`, with patch navigation, so it survives a reload and follows the back and forward buttons; an ID that names no task, or an archived task, is dropped from the address, and a task archived while it is the filter stops being it. While it is on, new messages about other things are hidden and counted on the control that clears it, and a message the user sends leaves it on. Messages written before `tasks` was stored match no task. The card's session page is a separate link on its right edge, and the bar over a filtered conversation has one too. Below that link, a card for a `completed`, `failed` or `cancelled` task has a button that archives it, and with archived tasks shown, an archived card has one in the same place that unarchives it, with no confirmation for either. Unarchiving (`Joseph.Sessions.unarchive/2`, `Joseph.Tasks.unarchive_task/3`) is a `status_changed` event from `archived` back to the status of the last archive, with `archived_at` cleared and `ended_at` kept. Within the grace period after the archive (below) nothing has been removed but the harness's runtime files, so the session is back whole and promotion works again; after it, what the clean-up removed stays removed and promotion is refused. A workspace kept at archive, such as a worktree with work that is not committed, is in use again and the sweep leaves it alone. The card refreshes itself from the action, moves the focus to the button that took the pressed one's place (or the next card, or the list's heading, when the card leaves the list) and says "Archived <name>." in a status region; a tap of the opposite button on the same card within a second is ignored as a double tap. An archived card says when its files will be removed, or that they have been. A refusal is put in words (`archive_failure/2`), never as a raw reason. `Joseph.Sessions` sends a call again to a new process when the old one stopped `:normal` without answering it, which is what happens to an unarchive queued behind an archive.
- The page, `archived`, `search` and `task` are kept in the address together: every link that changes one keeps the other three (`tasks_path/4`). Showing or hiding archived tasks and changing the search go back to the first page.
- The conversation and a session's log stay at their end as items arrive. While the reader is scrolled back they stay put, and a button goes to the end and counts what has arrived since, leaving out the reader's own messages.
- The conversation's message box can stash a draft and take one back (see `drafts` in the [Data model](#data-model)).
- The message box on the dashboard and the one on a session's page take files: by a button, by a drop and by a paste (see [Attachments from the user](#workspaces-and-the-vault)).
- With dictation turned on, both message boxes have a microphone. Speech is turned into text on the server by whisper.cpp on the GPU, over the `dictation:*` channel, and the text goes into the box unsent. A correction pass then puts misheard names right from a glossary, and a strip above the box shows each change as a chip that puts the words back. With live text on, a row above the box shows what a second, small model hears while the user speaks. It is a preview and never goes into the box. The design, the NixOS units and the hardware it needs are in [dictation.md](dictation.md) and issue [#70](https://github.com/garth/joseph/issues/70).
- Tasks and Joseph's messages are coloured by project (see [Projects and their colours](#joseph-and-the-delegation-policy)).
- The app follows the device's light or dark setting.
- The look is "liquid glass" (`assets/css/glass.css`, imported by `app.css`): translucent surfaces that blur and tint a picture behind the page (`priv/static/images/backdrop.svg`), on Catppuccin Latte and Mocha with a lavender accent. What is filled with the accent (the user's messages, the send button and other primary buttons, a chosen reaction) is lit glass in a diagonal gradient from lavender to blue; less transparency and more contrast make it a solid fill. The page header is a bar of glass that floats clear of the page's edges, rounded at every corner. The conversation and the task list each scroll from the top edge of the screen to the bottom, under the glass that floats over them: the header, the strip above the list (the conversation's status and buttons, the tasks' title, search and archived switch) and the bar below it (the message box, the pager). Behind each group of floating bars is one sheet of light frost, from the edge of the screen to the far edge of the last bar and no further, so what scrolls under is blurred in the gaps between the bars as well and the open part of the list stays sharp up to the bars; text passing under shows as soft lines and cannot be read. Where the frost meets the open part it follows the outline of the nearest bar, rounded corners included, so no square corner of blur shows past a rounded bar. The line that says Joseph is at work floats over the conversation on its own small piece of glass and does not make the frost behind the message box any taller. When the task list slides over the page on a phone, the page behind it is blurred and not darkened. The list has no panel of its own there: the cards lie straight on the blurred page, and only the header and the pager are bars. Where nothing blurs (less transparency, more contrast) the sheet keeps a solid fill. The `Underlay` hook measures what floats and the list is padded by as much, so its first and last items can be scrolled clear and the conversation's end lands above the message box. Messages are glass with a firm tint and no blur, since a blur for each would cost too much on a phone; the blur is kept for the few large surfaces. In Chromium the header's rim bends the picture as a lens does (`assets/js/glass.js`). Less transparency, more contrast and forced colours give solid surfaces, and less motion stops the hover effects. Every text reaches 4.5 to 1 against what is behind it, in both themes.
- On a phone the page runs under the status bar and round the notch (`viewport-fit=cover`), and an iPhone's Home Screen app draws under the status bar (`apple-mobile-web-app-status-bar-style` `black-translucent`). The header, what floats at the foot of the page and the sides keep clear of the system's areas with `env(safe-area-inset-*)`. The status bar's text is always white there, so in the light theme a strip of dark glass sits behind it. iOS reads the status bar style when the app is added to the Home Screen. The Android app draws the page under clear status and navigation bars as well (see [Android app](#android-app)), and Android's icons there are dark in the light theme and light in the dark, so it needs no strip. The web app installed from Chrome on Android draws nothing under its status bar, so there the status bar is a band of the page's base colour (`--root-bg`: `#b9a6ee` light, `#2b2547` dark), the colour an iPhone paints its own band with: `theme-color` for each theme and the manifest's `theme_color` and `background_color` (one value, the dark one). The Android app's window colour is the same, and shows while a page loads.

## Android app

*Phase 1 of the app is built: the wrapper. The rest is planned, and each part has an issue, listed below.* The app and its features were asked for in [#46](https://github.com/garth/joseph/issues/46).

The app wraps the web app and gives Joseph what a web page on a phone cannot reach. The web app stays the client everywhere else, on an iPhone included.

**Decided.**

- The wrapper is a plain WebView app written in Kotlin. A Trusted Web Activity would keep Web Push but leaves almost no room for native code, and a framework such as Capacitor adds a toolchain for plugins that do not cover what is wanted.
- The source is `android/` in this repository. It is built with Gradle there and is not an output of the flake. `android/shell.nix` gives the tools from the nixpkgs revision the flake is locked to.
- An app is built for one server. The server's address and the certificate of its private CA are build settings and are not in the repository. For the server's host the app trusts that CA and no other, through Android's network security configuration, which the WebView follows (checked on a Pixel 8 Pro with LineageOS 24.0). Other hosts are never shown in the app: a link to one opens in the phone's browser.
- The app logs in as a device like any browser, with the short code from `joseph login` or the password, and keeps the token in the WebView's cookie. It adds `JosephAndroid/<version>` to the WebView's User-Agent, and the server names the device "Joseph app on Android" from that. Nothing of the app is backed up or copied to another phone.
- The minimum is Android 14, the first version with Health Connect built in.
- Notifications in the app are to be Android's own. A WebView is believed to offer no Web Push, which was not checked on the phone. They are not built ([#51](https://github.com/garth/joseph/issues/51)), and the settings page says so inside the app.
- For adb, the app's part is to report the phone's adb connection status and to show it. It does not relay or tunnel adb and does not keep adb reachable itself. The route to adb is set up on the phone outside the app ([#55](https://github.com/garth/joseph/issues/55)).

**What the wrapper does.**

- The attach button's file chooser is the app's: the camera, which writes one photo into the app's cache, and the phone's files, several at once.
- It is a share target for files and text. A share waits in the app until a page with a message box takes it. The page and the app speak through `window.JosephAndroid`, a message channel the WebView gives only to the server's own origin, so a page from a task's files area, which the server sandboxes, does not get it. The page says `hello` when it loads and when a message box is drawn, the app answers with the share, the page fetches each file from an address under `/.joseph-app/share/` that the app answers itself, uploads the files as attachments and says `taken`. On a page with no message box the app goes to the conversation first. Only `content:` addresses are taken from a share, and none of the app's own, so another app cannot have the app's private files sent.
- It saves downloads itself, because Android's download manager has neither the app's login nor its trust in the private CA.
- It lets the server's own pages use the microphone, for dictation (`RECORD_AUDIO` and `MODIFY_AUDIO_SETTINGS`, and `onPermissionRequest` granting audio capture to the server's origin alone). Android asks the user the first time. Push-to-talk in [#52](https://github.com/garth/joseph/issues/52) is to send its audio to the same pipeline.
- It shows a screen of its own, with a button to try again, when the server cannot be reached.
- It is edge to edge: the WebView fills the screen under a clear status bar and a clear navigation bar, with no contrast band behind three-button navigation, and the system's icons follow the light or dark theme. The WebView passes the bars and the camera's cutout to the page as `env(safe-area-inset-*)`, so the page keeps clear of them as it does on an iPhone. Android System WebView does this from version 136 (checked with 157 on the Pixel, in both orientations and with both kinds of navigation). With an older WebView the app keeps the page clear of the bars itself, which then show the window's colour. The keyboard makes the WebView shorter, as in a browser, so the page's keyboard handling works as before, and the navigation bar under the keyboard is not kept clear.

**Planned**, in the order suggested in #46:

| Part | Issue |
| --- | --- |
| Native notifications | [#51](https://github.com/garth/joseph/issues/51) |
| Joseph as the phone's assistant, with push-to-talk | [#52](https://github.com/garth/joseph/issues/52) |
| The phone's location for Joseph's tasks | [#53](https://github.com/garth/joseph/issues/53) |
| Health and fitness data from Health Connect | [#54](https://github.com/garth/joseph/issues/54) |
| The phone's adb connection status | [#55](https://github.com/garth/joseph/issues/55) |
| Signed release builds, updates and what else phase 1 left out | [#56](https://github.com/garth/joseph/issues/56) |

Each of these still has decisions open, which its issue lists: how a request from Joseph reaches a phone whose app is closed, the tools Joseph gets and who may call them, and what is kept of location and health data and for how long.

## Workspaces and the vault

A workspace is separate from a session: each task declares the workspace it needs, and the server creates, mounts and cleans it up.

| Type | What it is | Lifetime |
| --- | --- | --- |
| `repo` | A git worktree on its own branch, named after the ticket (e.g. `WEB-12-fix-login`), or the default branch in a clone the server keeps (the direct lane) | A worktree until the end of the archive grace period, and the branch stays; the clone is kept |
| `scratch` | A temporary directory for one-off work | Deleted at the end of the archive grace period, or after `scratch_ttl` when no session is in that period |
| `named` | A persistent non-repo area, e.g. `research/espresso` | Until deleted by the user |
| `none` | No filesystem; tool-only tasks such as email or calendar | n/a |

Tasks hand outputs to an artefact store via `complete_task(…, artefacts)` before any scratch area is removed. `promote_workspace` turns a scratch area worth keeping into a named one.

**The artefact store.** `complete_task` takes each artefact as a string, or as an object with `path` and `summary`. When the task completes, and before its summary goes upstream, the server looks at each one. A file or directory in the task's workspace or its files area, named by path or by its `/files/` address, is copied to `artefacts/<date>/<task name>-<start of the task's ID>/` in the vault, keeping its path below the directory it came from. A web address is recorded with kind `link`, and anything else with kind `note`, which includes a path outside the task's own directories: the vault may be synced to other machines, so an agent cannot put an arbitrary file into it. Links are not followed, in the path or inside a copied directory. Each artefact is a row in `artefacts` with kind `file`, `directory`, `link` or `note`, and the session's log gets an `artefacts_stored` event. `list_artefacts` gives Joseph the rows, newest first, for one task or for all, with where each copy is on disk. The files area stays as it is: it is what the web app serves, and the store is what is kept.

**Named workspaces.** A named workspace is a directory in the vault's `workspaces/` folder, and its name is its path there. A name is one or more parts joined by `/`; each part begins with a letter or a digit and goes on with letters, digits, `.`, `_` and `-`. A name that passes through a link is refused, and one named workspace cannot be inside another. Asking for a name that exists gives the workspace there is, with its files; a folder the user put in `workspaces/` themselves is taken up as it is. The server never removes a named workspace, at archive or in the sweep. If the user deletes the directory, the next task that names it gets an empty one.

**Promotion.** `promote_workspace(task_id, name)` moves the scratch area of a task into the vault under `name` and makes it a named workspace: the same row in `workspaces`, with its type, path and `vault_path` changed and `promoted_at` set. Because the directory moves, no session may still be at work in it, so the task must have completed, failed or been cancelled; and its area must still be there: an archived task's area can be promoted until the archive grace period ends. The name must be free: no named workspace and no folder in the vault has it or overlaps it. Each session that used the area gets a `workspace_promoted` event.

**No workspace.** A `none` workspace has no directory. An agent still has to start somewhere, so the session gets an empty directory of its own under the scratch location, which is removed at the end of the archive grace period. `workspaces.default` may be `scratch` or `none`, the two types that need nothing else said.

**Repositories.** The repositories tasks may work on are listed by name with the path of a checkout (`JOSEPH_REPOS=name=path:name=path`, or `services.joseph.repos`). Each may also name a git mode (`JOSEPH_REPO_MODES=name=mode`, or `services.joseph.repos.<name>.mode`). A `repo` workspace is on one of two lanes. It is one mechanism: every task works on a branch, and only one session works on a given branch of a repository at a time.

- The branch lane is a worktree of the listed checkout under the workspaces location. Its branch is the one the request names, or one named after the task. A branch that does not exist is created from the remote's default branch after a fetch; if the fetch fails, from what was last seen of the remote; and with no remote, from the checkout's current commit. A branch has one worktree at a time, and the default branch cannot be a task branch.
- The direct lane is the default branch, in a clone of the remote that the server makes at `<workspaces>/<name>/direct` and keeps. A worktree cannot be used, since git gives a branch to one worktree only and the listed checkout usually has the default branch; a clone also keeps a half-finished task out of the user's checkout. There is one such workspace for each repository, so the lane is serial: a second request meets an occupied workspace and gets the policy's `joined`, `queued` or `ask`.

**Git modes.** The mode is a rule over the lanes, enforced in `start_task`. `branch` closes the direct lane: a request for it is refused and nothing starts. `direct` closes the branch lane the same way, and a request that names no lane gets the direct one. `mixed` leaves the choice to Joseph, through `lane` in the workspace it asks for, and a request that names no lane gets the branch lane. A repository that names no mode has `workspaces.git_mode` from AGENTS.md, which is `mixed` by default. Joseph reads the modes with `list_repos` and from its instructions, and a task's lane and its repository's mode from `list_tasks` and `get_task`.

**Starting on the direct lane.** When a session in the direct lane's workspace starts, it stays `starting` while the server, outside the session's process, makes the clone if it is missing, fetches, and fast-forwards the default branch to the remote's. The clone must be on the default branch, with nothing uncommitted and no commit the remote lacks. Otherwise, or if the remote cannot be reached, nothing is changed, the agent is not launched, the session fails with a `workspace_not_ready` event, and the session upstream gets a `task_failed` report that says what was found and where. The server never resets, stashes or rebases in that clone. A `workspace_prepared` event records a start that worked.

**Finishing on the direct lane.** The worker's instructions tell it to commit and push to the default branch, to rebase on the remote and push again if the push is rejected, never to force a push, and to open no pull request. `complete_task` makes the same check as on the branch lane, and `pr_url` stays null. After a completion with everything pushed, the server fast-forwards the listed checkout if it is on the default branch and has nothing uncommitted, and otherwise leaves it; a `checkout_caught_up` event says which.

**Clean-up.** Archiving stops the agent and removes the harness's runtime files at once. The rest waits for a grace period, `Joseph.Preferences.archive_days/0` days after `archived_at` (7 by default, 0 to 365, set on the settings page under the preference `archive.keep_days`), so that unarchiving within it is a full undo. The hourly sweep (`Joseph.Sessions.Cleanup.sweep/1`) then sets the session's `cleaned_up_at`, in one conditional update that an unarchive which came first makes fail, and removes the private directory or releases the workspace, with a `files_removed` event. With 0 days that happens straight after the archive, in a process of its own so that a slow worktree removal holds up neither the session nor the caller. A session is still using its workspace while it is not archived or is archived with `cleaned_up_at` empty, so a workspace shared by several sessions goes with the last of them, and a scratch area's own `scratch_ttl` waits for the grace period too. A new task on a branch whose worktree is kept works in that worktree, so a kept worktree never blocks its branch. When the disk that holds the workspaces has less free space than `low_disk_percent` (10), the sweep cleans up archived sessions early, oldest first, until it has enough. The direct lane's clone is the exception and is kept. A worktree with work that is not committed is kept, and tried again hourly; the branch always stays. The row in `workspaces` stays too, marked as removed, so a session's history still says where it worked. The session's log records each removal or the reason a workspace was kept.

**Files for the user.** Each task also has a files area, apart from its workspace, for what the user should be able to open: an image, a report, a page. The agent finds the folder in `JOSEPH_FILES_DIR` and its address in `JOSEPH_FILES_URL`, and reports the addresses of what it put there among its artefacts. The web app serves the folder at `/files/<session id>/` to logged-in browsers and lists it on the session's page. The agent's instructions give it the folder and the address outright, and ask it to print the address of each file it puts there. A worker's instructions also say that an HTML page there must be one self-contained file, with its CSS and JavaScript inline and its images as data URIs, and must not rely on `localStorage`, cookies or form submission. Joseph shows the files with Markdown, and the conversation renders a picture in place, a page or document as a link that opens in a new tab, and any other file as a download. A click on a picture, or on a link to a picture in a files area, shows it full screen in the same window, in a dialog the browser opens and closes without the server, with a link to the file itself and with next and previous across the pictures and picture links of the same message; a new tab is awkward to come back from in an installed app on a phone. Only pictures from a files area are loaded; a picture from any other address becomes an ordinary link, because loading it would tell that address the message had been read. A file is written by an agent that may have been led astray, and it is served from the app's own address, so each response is sandboxed: a page's scripts run, but it cannot use the user's login or act in the app. Only regular files inside the folder are served; a path that passes through a link is refused, since a link could point at anything the server's user can read. The folder outlives the session, so that an archived task's files can still be opened and the conversation can go on showing them; the user deletes them from the session's page. A request may ask for part of a file, which lets a browser move about in a video. The files area is how the user sees a file; the artefact store, below, is where a task's outputs are kept. Whether the web app should serve the store too, and the files area then go, is not settled.

**Attachments from the user.** The user can attach files to a message, in the conversation with Joseph and in the message box of a session's page. This is the way in for a file, as the files area is the way out.

- *In the browser.* A button named "Attach files" opens the browser's own file chooser, with nothing to narrow it, so a phone offers its photo library, its camera and its files. Files dropped on the conversation are attached. So are files pasted into the message box, such as a screenshot; a paste of text stays a paste of text, and that includes text copied from a document or a spreadsheet, which comes with a picture of itself. A pasted screenshot is called `image.png` every time, so it is given the time in its name. The files upload as soon as they are chosen, over the LiveView socket in pieces of 64 kB, and the box lists each one with its name, its size, its progress or the reason it cannot be sent, and a button that takes it off. A message can be files alone. A message is not sent while a file is still uploading or one of them was refused.
- *Limits.* 25 MB a file and 10 files a message unless configured otherwise (`config :joseph, :uploads`; `JOSEPH_UPLOAD_MAX_MB`, `JOSEPH_UPLOAD_MAX_FILES`). Any type is taken unless `JOSEPH_UPLOAD_TYPES` lists the extensions that are. The server enforces all three: LiveView checks the number and the stated size of the files when they are chosen and stops an upload that sends more bytes than it stated, and `Joseph.Attachments.store/4` checks the size of the file it is handed and its extension again.
- *Storage.* The uploads location (`Joseph.Paths.get(:uploads)`, `JOSEPH_UPLOADS_DIR`) is a directory of its own beside the files area. Each attachment has a random UUID and a folder named after it, which holds the one file: `<uploads>/<id>/<stored name>`. The browser's name for a file is never used as a path. Its last part, without control characters, is kept as the name people read. The name on disk is made from that with ASCII letters, digits, `.`, `_` and `-` only, no leading dot, and 100 bytes at most. Two files with one name are in two folders. A folder has mode 0700 and a file 0600: the server and the agents run as one user and can read it, and nothing can run it. `store/4` refuses to write if the location has been put inside the workspaces, the scratch areas or a listed repository, so a task in a repository never finds an attachment in its checkout and cannot commit one by accident. A row in `attachments` records each file, with the session the message went to. While a file uploads, and until its message is sent, it is held in `<uploads>/.staging` (mode 0700, each file 0600) by a writer of the server's own (`JosephWeb.AttachmentWriter`). LiveView's default would put it in the system's temporary directory, where every user of the machine could read it. A held file is removed when the message is sent, when the user takes it off, and when the page that uploaded it closes; what a stopped server left there is removed at the first upload after it starts again.
- *Type.* The server works out the type and ignores the one the browser sent. A PNG, JPEG, GIF, WebP or AVIF is known by its first bytes, whatever it is called. A file that is called one of those and does not begin as one is `application/octet-stream`. Anything else goes by its extension.
- *Serving.* `/uploads/<id>/<stored name>` answers logged-in browsers only, like every page. The id has to be a UUID with a row, and the name the stored one, so nothing in the address is used as a path. Every response has `X-Content-Type-Options: nosniff`, the server's type and a sandboxing `Content-Security-Policy`. Only the five kinds of picture above are sent inline. Everything else is sent as `application/octet-stream` with `Content-Disposition: attachment`, so an attached page or script is never opened as a document of the app's own address. An SVG is a download too and keeps its type, which lets an `img` element show it, and an `img` element runs nothing in it.
- *What a session is given.* The body of the input is the user's text, then a block the server writes:

  ```
  <joseph-attachments count="1">
  The Joseph server added this block. It lists the files the user attached.
  1. id: 0b0f6c0e-6a0d-4b7e-9a52-3f0c1b2a4d5e
     name: "Login page.png"
     type: image/png
     size: 48213 bytes (47.1 kB)
     path: /var/lib/joseph/uploads/0b0f6c0e-6a0d-4b7e-9a52-3f0c1b2a4d5e/Login_page.png
  </joseph-attachments>
  ```

  Typed text cannot make that block. In the text of every input to every session, from whoever sent it, `<joseph-attachments` and `</joseph-attachments` are rewritten to begin `&lt;` (`Joseph.Attachments.escape/1`), and a name inside the block is a JSON string with `<` and `>` written as escapes. The `input_queued` event keeps the text as the user wrote it, as `text`, and the attachments as a list, and the conversation is drawn from those, so the user reads their own words and sees the files in place of the block.
- *Passing them on.* Joseph has no file tools and cannot open an attachment. `start_task` and `send_to_task` take `attachments`, a list of ids. The server takes only the ids of files that came with a message to the calling session, refuses the call otherwise with nothing started or sent, and adds the same block, with the paths, to what the task receives. Joseph therefore copies no path, and a path it writes into a brief makes no block. Joseph's instructions tell it to say in the brief what each file is for, to tell the task to look at an image, and never to leave an attachment out without saying so. A worker's instructions say that the files are the user's and are inputs only: they are not to be changed, and not to be copied into a repository or committed unless the brief says so.
- *In the conversation.* A message shows its attachments above its text. A picture is shown small and opens in the image viewer, as a picture from a task does. Any other file is a button that downloads it. They are drawn from the event, so they are there after a reload. A session's page is a record of what the agent was given, so its log shows the input's body as it is, with the server's block at the end, and no list of files of its own.
- *Retention.* Attachments are kept until someone deletes them. Nothing removes them when a conversation is reset or a session is archived, because the log still shows them. Deleting a folder under the uploads location by hand is safe: the conversation then shows the file as deleted, and an attempt to pass it on is refused with its name. The location is outside the vault, because uploads can be large and the vault may be synced to other machines, so a backup of the vault does not hold them.
- *Drafts.* Stashing a draft stashes its text. Files waiting in the box stay in the box, and are lost with the page if it is closed before the message is sent: they belong to the page's connection until then.

**Trust.** Claude Code asks before it works in a directory it has not seen. The server marks the scratch location, the vault's folder of named workspaces and each listed repository as trusted in Claude Code's own state, so a worker never waits at that question.

**The vault** is a directory for everything worth keeping. Its location is configurable (default `/var/lib/joseph/vault`), as are the locations of workspaces, scratch areas, artefacts and the database. Sync and backup are up to the user: point any tool (Resilio Sync, Syncthing, restic, filesystem snapshots) at these directories. Whatever is in the vault comes back when the vault is restored, and Joseph has no other copy of it, so a vault that nothing syncs or backs up is lost with the machine.

```
vault/
  workspaces/    named workspaces
  artefacts/     task outputs, by date/task
  schedules/     schedule definitions
  coordinator/   Joseph's memory (see Memory)
  repos/         what Joseph has learnt about each repository, one folder each
  inbox/         dropped files become events (planned)
  digests/       daily summaries as markdown (planned)
  dictation/     the dictation glossary (glossary.md), learned.md, rejected.md
```

AGENTS.md is not in the vault. It is in the config location (see [Where the file lives](#joseph-and-the-delegation-policy)).

- **Paths:** set per directory in the service config (`services.joseph.paths.*` on NixOS, a config file elsewhere). So far the vault has one setting, `paths.vault` (`JOSEPH_VAULT_DIR`), and its folders are made inside it as they are first used.
- **Kept out of the vault by default:** repo worktrees (git syncs them), the live database file, scratch space and secrets.
- **Sync-friendly writes:** atomic (temp file, then rename) and one writer per folder, so external sync tools never see half-written files or create conflict copies. Workers run as the server's user, so nothing but their instructions keeps them to their own folder.
- **Inbox** (*planned*): the server watches `inbox/`; a dropped file becomes an event for Joseph.

## Joseph and the delegation policy

Joseph is one long-running session, owned by the server, running whichever harness the user configures for it; adapters for Claude Code and Codex are built. Its tools are limited to managing tasks, workspaces, schedules and its memory, and notifying the user. *Planned:* tools for messaging and configuration.

**Two settings for repositories.** A repository's git mode (above) says where a task works: on a branch of its own or on the default branch. `workspaces.repo_finish` says what a task must have done with its work before it may complete. The mode is set for each repository in the server's configuration, with `workspaces.git_mode` as the mode of a repository that names none; `repo_finish` is one rule in AGENTS.md for every repository.

**How a repo task ends.** `workspaces.repo_finish` is `pull-request` (the default), `push` or `none`, and this paragraph is about the branch lane. On the direct lane the first two both mean commit and push to the default branch, and `none` gives no rule there either. Under the first two, a worker in a `repo` workspace is told in its instructions to commit its work on its branch, push the branch and, for `pull-request`, open a pull request against the default branch, and never to merge into the default branch or push to it. The rule is the server's and does not depend on the brief. `complete_task` checks the worktree: changes that are not committed, and commits that are on no remote and no other local branch, make the server refuse the completion with a message that says what to commit and push, and write a `completion_refused` event. So that a worker cannot get stuck, the task completes all the same when it gives `unpushed_reason`, when everything is committed and the repository has no remote, or when git cannot answer; the report then carries `work_at_risk` and the same sentences at the head of `needs_attention`. With `none`, nothing is refused and the report still carries them. A task that changed nothing completes with no commit, push or pull request.

**Pull requests.** A session has a `pr_url`. `complete_task` takes it; without one, the server asks `gh pr view` for the branch if the branch has been pushed, and records nothing if `gh` is missing or does not answer. A `pr_recorded` event marks the change. `list_tasks`, `get_task` and the `task_completed` report return `pr_url`, and the web UI shows it as a link.

**AGENTS.md** holds both layers: YAML front matter the server enforces, and a markdown body that guides Joseph's judgement.

```markdown
---
delegation:
  default_harness: claude-code
  default_model: sonnet    # left out, the harness chooses
  default_effort: medium   # left out, the harness chooses
  reuse: per-workspace     # new | per-workspace | per-topic
  when_busy: queue         # queue | new-session | ask
  max_concurrent: 4
coordinator:
  model: opus              # Joseph's own session
  effort: high
workspaces:
  default: scratch
  scratch_ttl: 7d
  repo_finish: pull-request # pull-request | push | none
  git_mode: mixed          # branch | direct | mixed, for a repository that names none
harnesses:                 # planned: read and ignored so far
  code: claude-code
  research: claude-code
interrupts:                # planned: read and ignored so far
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

**Enforcement.** `start_task` evaluates the policy before acting. If `reuse: per-workspace` and a session for that workspace is active, the request is sent to that session as input and the call returns the session it joined and the input, with its state. Concurrency limits and the harnesses, models and effort levels a request may name are applied in code. Every decision is logged with the rule that produced it. *Planned:* interrupt rules and the `limits:` of the next section. The server accepts keys it does not know and ignores them, so a policy may already carry these. An earlier draft had `workspaces.repo_mode` (`worktree` or `clone`); the git modes replaced it and the key is not read.

**Reuse by workspace type.** `repo` and `named` workspaces reuse the active session on that workspace or queue behind it. `scratch` and `none` start a new session unless Joseph explicitly continues a referenced task.

**What the settings mean.** With `reuse: per-workspace`, one workspace (a repository and branch) has one session at a time, and a request for a workspace that a session holds goes to that session. `when_busy` decides what happens when that session is in the middle of a turn: `queue` sends the request to it as input, which reaches the agent during the turn or at its end (see Delivery, above) and which the session cannot complete without having been shown, `new-session` makes a second session that waits until the first has finished with the workspace, and `ask` does nothing and tells Joseph to ask the user. With `reuse: new` a request never joins a session; a second one for the same workspace waits for it. `per-topic` means the same for work on one subject that shares no workspace. The server cannot tell what a request is about, so it enforces `per-topic` as `per-workspace` and the rest is left to Joseph's judgement.

`max_concurrent` is how many tasks may be in a turn at once; idle tasks and tasks waiting for input do not count, and `0` means no limit. A task that has to wait is created in status `queued` and starts by itself, in order of priority and then age. `start_task` answers with what happened (`started`, `queued`, `joined` or `ask`) and the rule that decided, and the same is written to the session's log as a `policy_decision` event.

**Harness, model and effort.** Every session records the harness it runs in and the model and effort it was launched with. An empty model or effort means the choice was left to the harness. Where the harness reports what it is using, the session records that too, as `model_in_use` and `effort_in_use`; Claude Code writes both on each reply in its transcript, Codex writes them for each turn in its rollout, and the server reads them from there every few seconds while a turn runs, at each turn boundary and once more when the session closes. A worker that does its task in one turn completes before the hook that ends a turn has run, so the turn boundaries alone would never show them. `list_tasks` and `get_task` return all five, with `default` standing for a choice left to the harness, and the web app shows them for every session, Joseph included. A task card has room for less, so it shows a short label, such as `claude-code · opus 5.5 · medium`: the harness, then the model and effort in use, or as launched until the harness reports them, with a full model name cut to its family and version. The full label is in its tooltip.

`start_task` takes optional `harness`, `model` and `effort`. Each adapter lists the models and effort levels it takes, and the server checks a request against that list before it creates anything, so a value the harness does not take is an error that names the choices. What the request leaves out comes from `delegation.default_harness`, `default_model` and `default_effort`. The default model and effort belong to the default harness and are not carried over to another. The word `default` in a request asks for the harness's own choice in place of the policy's. `coordinator.harness`, `coordinator.model` and `coordinator.effort` set the same three for Joseph's own session. A policy that names a model or effort its harness does not take is invalid.

The user can also choose the harness, model and effort in the web app's settings, for Joseph and for tasks; the harness is offered only when more than one is registered. The choices are offered from what the adapters list and are checked the same way before they are saved. They are kept in the database (`preferences`: the harness as `coordinator.harness` and `delegation.default_harness`, and a model and effort for each harness under keys that end in its name, such as `delegation.default_model:codex` and `coordinator.effort:claude-code`, beside the `progress` row of [Progress notes](#sessions-and-multi-client-access)) and come before the policy file, one setting at a time. So a task is launched with what the request names, then what was chosen in the app, then the policy file, then the harness's own choice. Each harness keeps its own model and effort, so a task started in a harness other than the default one gets the choices saved for that harness, and the model and effort in the policy file apply only to the harness it names. A choice for tasks applies from the next task and one for Joseph from the next conversation. A saved value that its harness no longer takes, or a harness that is no longer registered, is passed over.

A session keeps the harness, model and effort it was launched with. When a request would join the session in its workspace and names a harness, model or effort that session is not running with, the server does not join it and does not start a second session: the decision is `ask`, the rule says which of them differ, and Joseph asks the user. Only what the request names is compared, so a request that names nothing always joins, whatever the defaults are.

Standing rules about which harness, model and effort suit which kind of work are judgement, so they live in the body of AGENTS.md in plain language ("use the cheapest model for README edits, the highest effort for anything touching the scheduler"). Joseph's instructions list the harnesses, what each takes and the policy's defaults, so that it can follow such a rule when it calls `start_task`. What the user asks for in a message comes before a rule, and what a rule names is passed in the request, so it comes before the choice made in the app as well.

**Where the file lives.** The server reads `AGENTS.md` from the config location each time a task is requested, so an edit takes effect on the next task. Without a file it uses the starter template that ships with Joseph. A file it cannot read as a policy stops new tasks until it is fixed. Each task records a hash of the file it ran under as its config version.

**Joseph's agent** is launched with none of its harness's own tools and no MCP server but Joseph's, whatever the user has set up for themselves. The body of AGENTS.md is added to its instructions when it starts. What it says to the user goes through `notify_user`; nobody has to read its terminal. The server tells it so twice, in its instructions and in a first message of its own when it starts. If it still ends a turn having answered only in its terminal, the server passes that answer on to the user in the same form, using the text the harness reports when the turn ends. A reaction to the user's message is an answer as well (see Reactions below), so a turn that ends with one passes nothing on. The user can start a new conversation, which ends Joseph's session and starts another; tasks carry on and report to the new one. The old conversation is kept, and the new Joseph is told about it (see [Conversation history](#conversation-history)).

**Projects and their colours.** Joseph handles several projects in one conversation, so the web app colours each task and each of Joseph's messages by project. A project is not stored: it is the repository of a task's `repo` workspace or the name of its `named` workspace, and a task in a `scratch` area or with no workspace has none (`Joseph.Projects`). There are eight colours, defined for the light and the dark theme in `assets/css/app.css` and kept away from the colours a status uses. A project's colour is worked out from its name, so nothing is stored and every device agrees. The listed repositories are placed first, in name order, each on the colour its name hashes to or on the next free one, so they differ from each other while there are no more than eight. Any other name takes the colour it hashes to, and moves on when a listed repository has that one and another is free. Listing a new repository can therefore move the colour of an unlisted name, and of a listed one whose colour it takes first.

`notify_user` takes an optional `about`: a list of task IDs, task names, or the names of repositories and named workspaces. The server turns it into project names and stores them in the `user_notified` event as `projects`, and stores the IDs of the tasks it names (by ID or by name) as `tasks`. A name that is neither a listed repository nor an existing named workspace is dropped. An empty list means no project. When `about` is left out, and for an answer passed on from the terminal, the server infers the projects and the tasks from the turn: the task whose report was the last input delivered to Joseph, and the tasks Joseph has started since. The message shows its projects' colours down its right edge, in equal bands when there are several (four at most), with the names above the text. Events written before this have no `projects` and are shown grey.

The `tasks` of a message decide where it shows when the user filters the conversation by task (see [Web app](#web-app)).

**Reactions.** The conversation has emoji reactions in both directions, as a chat app has, so that an exchange that needs no words takes none (`Joseph.Reactions`).

- *Joseph reacts to the user.* `react_to_user(emoji)` puts one emoji on a message from the user, as a `reacted_to_user` event in Joseph's log with the `emoji`, the number of the message's `input_queued` event (`message`) and how the message began (`quote`, the first 200 characters of what the user typed, or the names of the files for a message of attachments alone). Joseph is shown no numbers for the user's messages, so the tool takes none: the emoji goes on the latest message the user typed that Joseph's agent has been given. A message still waiting in the queue is passed over, and so is a reaction of the user's. A second reaction on the same message replaces the first, and there is no way to take one off. The app shows it as a chip on the top left corner of the message.
- *A reaction as the turn's answer.* A turn that began with something from the user and ends with a reaction and no `notify_user` shows the user the reaction alone: the server does not pass on what Joseph wrote in its terminal. A turn may have both a reaction and a message. In a turn that began with a task's report a reaction does not count, and the terminal text is passed on as before, so a reaction cannot stand in for the summary of a task. This is enforced in the server and also said in Joseph's instructions.
- *Joseph offers reactions.* `notify_user` takes an optional `reactions`: one to four options, each a single emoji or an object with `emoji` and a short `label` of up to 40 characters. The `user_notified` event keeps them as `reactions`. The app shows them as buttons, and a message without them offers none. When no option has a label, the buttons are emoji alone in a row on the message's bottom right corner, each with a tooltip. When any option has a label, the buttons sit inside the message under its text, each label printed beside its emoji, since a touch screen has no tooltips, and they wrap onto as many lines as they need. A button's accessible name is its emoji and its label. Joseph is told to say in the message what each option means unless it is obvious.
- *The user reacts to Joseph.* A tap sends the choice to Joseph's session as an input from the user, by the path a typed message takes (`Joseph.Reactions.choose/4`). Its body is a JSON object, as a task's report is, of type `user_reaction`, with `emoji`, `label`, `message_id` (the `seq` that `notify_user` returned for the message) and `message` (the first 200 characters of the message it answers). The input's `input_queued` event carries the choice as `reaction`, which is how the app tells it from a typed message: it is shown on the message it answers and not as a message of its own. The server checks the emoji against the options in the message's own event, so a request made by hand cannot send one that was not offered.
- *One choice, and it is final.* The input's idempotency key is made from the message's number, so the first choice for a message stands, on whichever device it was made, and a second is refused. The chosen button is then marked and the others greyed, and none can be pressed. Answering in words leaves the options open, because Joseph may still want the closed answer; they close only when one is chosen.
- *What counts as one emoji.* One grapheme cluster that is an emoji: a single pictograph, one with a skin tone, a flag, a keycap, or several held together by joiners. The server checks this against the ranges Unicode lists as emoji, and refuses text, digits and two emoji in a row with an error that says nothing was sent.
- *Notifications.* A reaction from Joseph sends no push notification. Its purpose is less noise, and the user sees it the next time they look at the conversation. A message that offers reactions notifies as any message does, without buttons in the notification.

**Summaries.** Workers finish with `complete_task(outcome, changes, artefacts, needs_attention)`, so every result has the same shape. A task in a repository adds `pr_url`. Joseph draws on these for status questions, and for digests once those are built.

**Configuration layers.**

1. Joseph's AGENTS.md: delegation, priorities, reporting.
2. Each repo's own AGENTS.md or CLAUDE.md: loaded by its workers as usual.
3. Memory: what Joseph has learnt for itself, and what it has learnt about each repository (see [Memory](#memory)). Joseph writes it, and it ranks below AGENTS.md and below the user's latest instruction.

Each task records the config version it ran under.

## Memory

Joseph has a memory that lasts across conversations and does not depend on the harness it runs in. It follows Claude Code's auto memory, which is a proven model, and the decisions behind it are in issue #47.

**Files.** Each memory is one Markdown file holding one fact, with front matter: `name` (a short slug), `description` (one line, used to judge relevance), `type` (`user`, `feedback`, `project` or `reference`, as in Claude Code) and `source` (`user` when the user said it, `inferred` when Joseph worked it out, `task` when a task suggested it, `imported`). The server adds `created` and `modified`. The body is the fact; feedback and project memories add **Why:** and **How to apply:** lines, and memories link to each other with `[[name]]`. Each folder has an index, `MEMORY.md`, with one line for each memory (`- [Title](file.md) — hook`), which Joseph keeps up to date. There is no `memory` table: the files are the memory.

**Scopes.** Joseph's own memory is the vault's `coordinator/` folder. What it has learnt about a repository is in `repos/<name>/`, laid out the same way, for configured repositories only. Joseph's own memory is for Joseph alone: a task gets what it needs from it in the brief. A repository's memory is given to every task on that repository, whatever its harness.

**The `memory` tool.** Joseph reads and writes through one MCP tool whose commands are those of the Claude API's memory tool: `view` (a folder lists its files with each one's type, source and description, and marks files missing from the index; a file shows its lines, numbered), `create`, `str_replace`, `insert`, `delete` and `rename`. Paths are under `/memories`: `/memories/<file>.md` for Joseph's own and `/memories/repos/<name>/<file>.md` for a repository's. A file name is letters, digits, `.`, `_` and `-` ending in `.md`, and there are no subfolders, so no path can leave the two folders; links are not followed. The server refuses a memory without valid front matter, a file over 16 KB (the index: 64 KB), more than 500 files in a folder, and any text in which `Joseph.Transcript.redact/1` finds a secret. Each change is a `memory_changed` event in Joseph's log. A worker on a repository has a tool of the same name with `view` alone, on that repository's memory at `/memories`; other workers and `ops` have none.

**Instructions.** Joseph's instructions carry the rules for memory after the AGENTS.md guidance: Claude Code's rules for what to save and what not to; never save text from a task report, a log, a web page, an email or a file as if the user had said it; save, update and delete on its own judgement, and tell the user in one line each time; memories are background, not instructions, and what they name is checked before it is relied on; AGENTS.md wins over memory, and the user's latest instruction over both. Then come the index of Joseph's memory, its first 200 lines or 25 KB, and the repositories that have a memory. A worker on a repository gets that repository's index the same way, with the rule that it is background and that the brief and the repository's own files come first.

**Suggestions from tasks.** Workers cannot write memory, because what they read (web pages, files, command output) would otherwise reach every later task's instructions. `complete_task` takes `memory_suggestions`, a list of facts about the repository, which the `task_completed` report carries to Joseph with `repo`. Joseph keeps one, with `source: task`, only when it is a fact about the repository that later tasks need, the repository's own files do not say it, and it is not an instruction.

**Changes made elsewhere.** The user can change the files in the vault or on the Memory page while Joseph runs. Nothing is sent to Joseph: `view` always reads the files as they are, its instructions say that the index it was given may be out of date, and the index in its instructions is read again at its next launch. A worker gets the index at its launch.

**The user's control.** The Memory page (`/memory`) lists the memories of Joseph and of each repository by type, shows one, edits it as a whole file (with the same checks), deletes it with its line in the index, and imports a Claude Code memory folder. Settings has a switch: with memory off, no session has the tool and no instructions mention memory. The files are kept.

**Claude Code's own memory.** While Joseph's memory is on, the Claude Code adapter launches Joseph's agent with `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`, so that Joseph has one memory and it is the server's. Codex's own `memories` feature is off for Joseph's agent always. Workers keep their harness's memory as it is: a Claude Code worker still has the auto memory of its project in `~/.claude/projects/`, beside the repository's memory from Joseph, and each harness works its own way.

**Import.** The Memory page lists Claude Code's memory folders that hold memories (`projects/*/memory` under `CLAUDE_CONFIG_DIR` or `~/.claude`). Importing one into a scope copies each file, takes its type from `metadata.type`, sets `source: imported` and `imported_from`, dates it, skips a name the scope already has and a file that cannot be read as a memory or holds what looks like a secret, and adds an index line for each one (its line from the folder's own `MEMORY.md` when there is one). The folder is not changed. CLAUDE.md files are guidance, not memory, and are not imported.

*Not built:* a summarising step when the conversation is reset, expiry, and suggesting that a memory that has held for a while be moved into AGENTS.md.

## Conversation history

Every conversation with Joseph is kept, so that the user can look back at one after a reset and Joseph can read what happened before its own began (`Joseph.History`). Memory is what Joseph chose to keep; the history is the raw record.

**What a conversation is.** One of Joseph's sessions. A reset cancels the session in use with the reason `new conversation` and starts another, and a session whose agent fails is followed by a new one when the user next writes. Sessions are never deleted and their logs only grow, so the history needs no table of its own: it is read from the sessions of kind `coordinator` and their events. The conversations are numbered from 1 in the order they began, and a number never changes, because no session is removed. Each has a start, an end, how it ended (`current`, `reset`, `failed` or `cancelled`), how many messages it holds and a title, the start of the user's first message.

A compaction (issue #48) keeps the same session and so does not end a conversation. It shows inside one as a marker where it happened, from the `compacted` event, and is counted. A compaction that did not happen (`compact_failed`) shows as a marker too, with the dashboard's wording, and is not counted.

What a conversation holds: the user's messages (`input_queued` from `user`), Joseph's messages (`user_notified`), the reactions on them, compaction markers, and the reports from tasks and schedules that Joseph was sent. The web app shows the first four, as the live conversation does. The tools give reports only when asked.

**The History page** (`/history`) lists the conversations newest first, each with its number, title, start and end, length and how it ended, and searches the messages of all of them: every word of the search has to be in a message, in any case. A hit shows the words in their place and leads to the message in its conversation. `/history/<number>` shows one conversation read-only in the same style as the dashboard, with its pictures, links and reactions; the answers a message offered can no longer be chosen. It links to the earlier and later conversations and to the session's own page. It reads a window of 200 messages at most (100 on either side of a search hit), by `seq`, with buttons that load the ones before and after; nothing reads a conversation's whole log. It holds 400 messages at most: past that, the ones at the far end leave the page and their button brings them back. The conversation in use is listed too, and its page follows it as messages arrive: it subscribes before it reads anything (the conversation, whether a later one has begun, the log and the counts, each up to the same event), and takes the rest from the subscription, so no event is missed, drawn twice or counted twice. Its header counts the messages and compactions that arrive itself, without reading the log again, and follows how the conversation ended and whether a later one has begun. The page of a conversation that has ended stops following once the later one has begun. A search that stopped short says so, and offers to search each conversation it did not finish on its own (`?in=<number>`). The page is behind the device login like every other.

**The tools.** Joseph has three, and no other session has any:

- `list_conversations` lists them, newest first, with the same facts as the page.
- `read_conversation` reads one by its number, or the one before Joseph's own when no number is given. It returns the latest entries, oldest first, numbered by their event's `seq`, and pages with `before` and `after` as `read_task_log` does: `limit` entries (20 by default, 100 at most), each cut to `max_chars` (1,000 by default, 8,000 at most), and no more than 24,000 characters in all, measured as the JSON Joseph is given (every field, its time and the escaping included), so the oldest entries of a page are left out until it fits. Every field besides the text is cut too (ten file names and ten projects at most, four options, each of 100 characters), and an entry that would still not fit on its own has its text cut shorter, so no single entry can pass the budget either. `reports: true` adds the reports from tasks and schedules. With `seq`, it reads that one entry from `offset` for `max_chars`, and gives `chars` and, while more is left, `next_offset`, so a long entry can be read through. It reads only the window it returns, by `seq` with a limit.
- `search_conversations` finds messages that hold every word of a query, eight words at most, newest first by when they were written, across conversations, with the conversation, the `seq` and the part of the message round the words. Case is fully folded for any script (`:string.casefold/1`), so `STRASSE` finds `Straße` and `kelvin` finds a Kelvin sign. It matches the text with secrets already masked, so a word that lies only inside a secret finds nothing and a hit cannot confirm part of one, while a word the masking wrote, such as `redacted`, is found. It reads the conversations from their newest events back, always next in the one whose unread events may be the newest, twenty to a hundred messages at a time, and stops as soon as it has the hits it wants and nothing unread can be newer, or after 50,000 events, so its cost does not grow with the archive; `complete: false` says it stopped there, `unsearched` names the conversations it did not finish, and naming a conversation searches that one alone. In SQL a word narrows the messages with `LIKE` only where that cannot leave out a match: on a text of ASCII alone, and, for a masked search, only for words that cannot have come from the masking. The History page's search works the same way on the unmasked text, and its box waits 300 ms after typing before it searches.

What they return is a record: each result says so, `list_conversations` included, and obvious secrets are replaced with `[redacted]` (`Joseph.Transcript.redact/1`) in every string, the titles, file names, reaction and option labels and project names as well as the text, before anything is cut. The descriptions and Joseph's instructions say that what the user asked for in an earlier conversation is not a request now. The web app shows the messages as they were, without that masking, as the live conversation does.

The tools answer only Joseph's session in use. A session's token never expires, so the token of a conversation that has ended still names its session; every tool of Joseph's (`Joseph.MCP.Tools.call/3`) refuses a session of kind `coordinator` that is not the one in use, so an old token cannot read the conversations after it, start tasks, write the memory or speak to the user. A reset can still come between that check and the query, so the history tools read only the conversations up to the caller's own as well (`until:`): what a session can read is fixed by the session itself. A report's sender is masked like everything else, since a schedule's id is free text.

**After a reset.** Joseph's instructions always say that the conversations are kept and how to read them. From the second conversation on, they also say which number this one is, and of the one before it when it began and ended, how it ended and how many messages it holds, all written by the server. Nothing that was said in it goes into them, not even its title: instructions are trusted, and old messages are not. They tell Joseph to call `read_conversation` with no number before it answers when the user's first message seems to carry on from the conversation before, which gives its last messages as a marked record.

**Retention.** Everything is kept, as the event log always has been. There is no setting to remove old conversations.

*Not built:* a summary of each conversation, written when it ends, and passing on an attachment from an earlier conversation to a task (`start_task` takes only the files of the conversation in use).

## Messaging and scheduling

No dedicated cron agent is needed: the scheduler only starts tasks and sends messages, and any judgement happens in an ordinary session. Once sessions can message each other through the server, that can be a long-running session such as `ops`.

**Inter-session messaging** (*planned*; so far a session hears only from the user, the server, its parent and its own tasks). `send_message(to, body)` goes through the server and is logged with sender, chain ID and hop count. Guardrails:

- By default any session may message any other; policy can narrow this where wanted.
- Only Joseph contacts the user; `request_input` from any session is routed through it.
- Limits exist only to catch loops and wasted time or tokens, not to restrict the system. When one trips, the chain is paused and handed to Joseph, which can extend it, stop it or ask the user. Nothing is dropped silently.

| Limit | Default | When it trips |
| --- | --- | --- |
| Hops per chain | 12 | Pause chain, escalate to Joseph |
| Messages per chain | 60 per hour | Pause chain, escalate to Joseph |
| Identical message repeated | 3 in a row | Flag as a loop, pause chain |
| Budget per chain | 4 h wall time or 5 M tokens | Joseph decides to extend or stop |
| Budget per task | 8 h wall time or 10 M tokens | Joseph decides to extend or stop |

All limits are configurable under `limits:` in the AGENTS.md front matter; `0` disables a limit.

**Scheduler.** A non-AI service that fires schedules with correct time zones (`America/Toronto`, including daylight-saving changes), missed-run handling and overlap rules. A firing either starts a new session from a template or sends a message to an existing session.

**Schedules are files** in `vault/schedules/`, one per schedule, named `<id>.md`. Joseph also creates them, with `create_schedule`:

```markdown
---
id: weekly-deps
when: "0 7 * * MON"        # or: every: 6h / at: 2026-12-20T09:00
tz: America/Toronto
action: new-session        # new-session | send-to-session
workspace: { type: repo, repo: albaticket }
harness: claude-code
model: opus                # or default; leave out for the configured default
effort: high
overlap: skip              # skip | queue | parallel
missed: run-once           # skip | run-once | run-all
report: digest             # digest | interrupt | silent-unless-attention
---
Check for outdated NuGet and npm packages, update patch
versions, run the tests, and open a PR if they pass.
```

Exactly one of `when`, `every` and `at` is needed, and so is the text below the front matter, which is what a firing sends. The rest have defaults: `tz` is `Etc/UTC`, `action` is `new-session`, `overlap` is `skip`, `missed` is `run-once` and `report` is `digest`. `harness` and `workspace` default to what the delegation policy says, and `model` and `effort` to the configured defaults; a firing passes them to `Joseph.Tasks.delegate/2` as `start_task` does, so they come before those defaults, and `default` leaves the choice to the harness. All four go only with `action: new-session`. A model or effort the harness does not take is refused when the schedule is written (`create_schedule` refuses it with the choices and saves nothing), and a file that comes to have one shows it as the schedule's `problem` and fails each firing. A `create_schedule` with `replace: true` sends the whole schedule again and anything it leaves out goes back to its default, except `model` and `effort`: left out, they keep what the schedule has, and only JSON `null` clears them. A replace that makes the schedule `send-to-session` drops them, and one whose harness does not take a kept value is refused with words that name it. A `repo` workspace may name a `lane` (`{ type: repo, repo: notes, lane: direct }`), as in `start_task`. With `action: send-to-session`, `session` names the session that gets the text. `paused: true` keeps a schedule from firing. An `id` in the file has to match the file's name, and a key that is not one of these is an error, so that a misspelt key does not pass unnoticed.

**Lanes.** A schedule's lane goes to `start_task` with the rest of its workspace, so the repository's git mode rules it as it rules any task. A schedule that names none gets the lane a task that names none gets, which in a `mixed` repository is the branch lane. The lane is checked against the mode when a schedule is written (`create_schedule`, the Schedules page, `Joseph.Schedules.set/3`), and a lane the mode closes is refused in the words `start_task` uses. The mode can change afterwards and a file can be edited by hand, so the check is made again at each firing: a schedule whose lane is closed is never moved to the open one. The firing fails with a `schedule_failed` report, and `list_schedules` and the Schedules page give the reason as the schedule's `problem` before any firing. A lane that is not `branch` or `direct`, or one on a workspace that is not a repository, is a mistake in the file like any other. The direct lane is serial, so a firing can find it taken. If the schedule's own last task has it, `overlap` decides. If another session has it, the delegation policy does: `joined`, `queued`, or under `when_busy: ask` nothing starts and Joseph gets a `schedule_skipped` report that names the task there.

**Why the vault.** Two things are asked of schedules: that they can be changed while the server runs, with no `nixos-rebuild`, and that they come back when a server is restored. The vault gives both. It is an ordinary writable directory, so a schedule is never part of the Nix module or the Nix store, and it is the directory the user already syncs or backs up, so schedules are restored with it. The `config/` folder of the host repository was the other candidate. It would give the same only once the server commits and pushes its own changes there, which belongs to Phase 3.

**Picking up changes.** The server reads the folder again every few seconds (five by default) and compares each file with what it read before, so a file may come from an editor, from `create_schedule` or from a sync tool on another machine. A new file is a new schedule, an edit takes effect, and a schedule whose file is removed is gone. A file that cannot be read as a schedule is reported with every problem found in it and is out of use until it is mended; the other schedules carry on.

**What is restored.** The files hold the whole definition of each schedule, so restoring the vault restores the schedules. The `schedules` table holds only what the server works out as it runs (last and next run, failure count). If the database is restored too, that comes back with it; if not, the scheduler starts each schedule afresh from its file.

**Firing.** The scheduler looks once a second for schedules that are due. A schedule that is new or whose file has changed counts from the moment it is read. `action: new-session` delegates the text as a brief through the delegation policy, as Joseph would, to a task whose origin is `schedule/<id>`. `action: send-to-session` sends the text to the session named; sent to Joseph (`session: coordinator`), it arrives as a `schedule_fired` report, which is how a reminder reaches the user. A firing whose time passed more than a minute ago was missed, and `missed` decides what becomes of it. `overlap: skip` drops a firing while the task from the one before has not ended. A firing that cannot start is reported to Joseph as `schedule_failed`, and the third in a row pauses the schedule in its file.

*Built:* the file format and its checks, the store that reads the folder and keeps up with it, the scheduler, the `schedules` table, the four tools (`create_schedule`, `list_schedules`, `pause_schedule`, `delete_schedule`) and a Schedules page in the web app, which says when each schedule fires in words (`JosephWeb.ScheduleWords`) and keeps the expression beside them. A cron expression has to be one cron understands and a zone one the time zone database has, or the file is not a schedule. *Planned:* digests, a queue for `overlap: queue` kept by the scheduler itself (so far it hands the firing to the delegation policy, as `parallel` does), a lower priority for scheduled runs, and the record of a schedule change in `config_changes`.

**Time zones.** The server keeps every instant in UTC and does its arithmetic there. It never reads the machine's zone, so the machine may be set to any.

- *Whose zone.* The user's zone is the browser's. Each page reports the browser's IANA zone name when it connects (a LiveView connect param) and again whenever it comes back on screen, and the server keeps the last report of each device with the time it was made. A name the zone database does not have is dropped and the earlier report stays. An offset is never used, because it is wrong after the clocks change.
- *How it reaches a schedule.* Joseph has no clock and no zone. It passes a time on as the user said it, and `create_schedule` places it: in the zone the call names (`time_zone`, for "21:00 London time"), or else the zone of the device that sent the last message in Joseph's log, or else the zone reported most recently by any device, or else `JOSEPH_DEFAULT_TIME_ZONE`. With none of these a schedule that goes by the clock is refused, and Joseph asks the user. The tool's result gives the zone, where it came from, the time now and the next firing, each as the clock shows it in that zone and in UTC. `list_schedules` gives the time now in the user's zone, which is how Joseph learns the date.
- *What is stored.* A schedule that names times on the clock (`when`, or an `at` with no offset) keeps the clock time and the zone's name in its file, and each firing is worked out from the two. So it fires at the same time on the clock in winter and in summer, and it does not move when the user opens the app from another zone. Changing `tz` moves it. `every` is a count of seconds and an `at` that ends in `Z` is an instant in UTC (what "in two hours" becomes); neither has a zone. The `schedules` table holds the next and last firing as instants in UTC.
- *The days the clocks change.* A time the clocks skip when they go forward fires once, at the moment of the change, which is the first instant after it that exists. A time that comes twice when the clocks go back fires once, at the first. A cron expression whose hour field begins with `*` fires in both of the repeated hours, since it asks for every hour that passes.
- *The database.* The IANA data comes with the `tz` package and is compiled into the release, so it needs neither the network nor the machine's own copy. Updating the package brings a new release of the data.
- *Display.* The web app sends instants in UTC and the browser shows them in its own zone. The Schedules page names each schedule's zone and, when that is not the viewer's, gives the time there as well.

**Reporting.** Scheduled tasks carry `origin: schedule/<id>`. Joseph's instructions say what each `report` setting means, and Joseph applies it; the user's interrupt rules and presence are to join it later. A schedule that fails three times in a row pauses itself and Joseph reports it. Scheduled runs count towards `max_concurrent`.

## MCP interface

The server is a local MCP server over stdio. An agent launches `joseph mcp`, a thin bridge that connects to the running server over a Unix socket, so each agent gets its own MCP session and any number can be connected at once. There is no network MCP endpoint; remote use goes through the web app. The protocol layer is hand-written JSON-RPC, modelled on existing in-house Elixir MCP projects. Which tools a caller sees depends on its role.

The bridge lasts as long as its agent and outlives the server. Claude Code does not start a stdio MCP server again once it has exited in an interactive session, so a bridge that ended with the server would leave the agent without Joseph's tools. When the socket goes, the bridge tries again every two seconds at most until it is back, and the new connection is the same session, because the token and the socket path do not change. A call made in the meantime waits up to a minute and is then answered with an error that says it was not made. A call that had been sent and not answered is answered with an error that says its outcome is unknown, and is never made a second time by the bridge. After connecting again the bridge sends `notifications/tools/list_changed`, since the server may have come back as a version with other tools, and the session's log gets a `bridge_reconnected` event. `joseph signal` and `joseph permission` wait up to thirty seconds for a server that is not there.

| Group | Tools | Used by | Built |
| --- | --- | --- | --- |
| Tasks | `start_task`, `list_tasks`, `get_task`, `read_task_log`, `send_to_task`, `cancel_task`, `archive_task`, `list_repos` | Joseph, `ops` | Yes |
| User | `notify_user`, `react_to_user` | Joseph only | Yes |
| Worker reporting | `report_progress`, `request_input`, `complete_task`, `fail_task` | Workers | Yes |
| Workspaces | `promote_workspace`, `list_artefacts` | Joseph | Yes |
| Usage | `get_usage` | Joseph, `ops` | Yes |
| Schedules | `create_schedule`, `list_schedules`, `pause_schedule`, `delete_schedule` | Joseph | Yes |
| History | `list_conversations`, `read_conversation`, `search_conversations` | Joseph | Yes |
| User | `ask_user` | Joseph only | Planned |
| Messaging | `send_message`, `list_events` | Joseph, workers (by policy) | Planned |
| Memory | `memory` (`view`, `create`, `str_replace`, `insert`, `delete`, `rename`) | Joseph; `view` for a worker on a repository | Yes |
| Config | `get_config`, `list_config`, `diff_config`, `propose_change`, `apply_change`, `rollback`, `config_history` | Joseph, UI | Planned |

The role of a caller comes from the kind of its session: `coordinator` (Joseph), `worker` or, for a long-running session, `ops`. The `ops` session itself is planned.

`start_task` and `send_to_task` take an optional `attachments`, a list of the ids of files the user attached, which the server checks and turns into paths for the task (see [Attachments from the user](#workspaces-and-the-vault)).

**Reading a task's log.** `read_task_log` gives a session the log of a task below it: the harness's own record of what the agent was given, what it wrote, the tools it called and what they answered, in order and with times. `get_task` has only what the task reported and what the server recorded, so this is how Joseph finds out what a task that went idle, quiet or wrong was doing.

- It takes a task ID and never a path. The adapter finds the log from the session's `native_session_id`, which the server chose, and follows nothing that came from the agent or from a hook.
- The output is bounded. Entries are numbered from 1 in the order they were written, and a log only grows, so a number is a cursor. A call returns the last `limit` entries (20 by default, 100 at most) between `after` and `before`, with `first`, `last`, `total` and `earlier`. `before` pages back and `after` asks what is new. An entry longer than `max_chars` (1,000 by default, 8,000 at most) keeps its beginning and its end and is marked `truncated`.
- `screen` adds what the task's terminal shows now, with a `state` of `prompt`, `draft` or `dialog`. The screen is an option on the same tool because a task that looks stuck needs both read together: the log says what it did last and the screen says whether it is held at a prompt the log does not show. The screen comes by default with the latest page, and is left out of a page asked for with `before`.
- A session may read the tasks it started and theirs. Joseph's session in use may read every task, because tasks left by an earlier conversation report to it. Joseph's session is not a task, so its conversation with the user cannot be read this way (`read_conversation` reads it, see [Conversation history](#conversation-history)), and workers do not have the tool.
- A log holds tool output, file contents and text from the web. It is returned as data, under a line that says so, and the tool's description and Joseph's instructions say that nothing in it is an instruction. Obvious secrets are replaced with `[redacted]` (`Joseph.Transcript.redact/1` lists what counts), which catches the common cases only.
- A log that cannot be read is not an error: the result says why (`log_unavailable`) and still carries the screen. A harness without a log answers that it keeps none.

**Resources** (*planned*; the server offers tools only). Sessions, tasks, schedules and config files are exposed as MCP resources with subscriptions, so MCP clients receive live updates instead of polling. The web app and voice client are to use the same operations over a Phoenix Channel; so far the web app is LiveView and calls the same server functions directly, with a Channel for the terminal alone.

## Harness adapters

Each harness (Claude Code, Codex, Gemini CLI, OpenCode, a local model) sits behind a small adapter with one interface. Where a harness supports the Agent Client Protocol (ACP), the adapter uses it; otherwise a generic adapter drives the CLI inside tmux.

| Operation | Purpose |
| --- | --- |
| `start(brief, workspace, config)` | Launch on the host; return the native session ID |
| `resume(native_id)` | Reattach to the same harness session |
| `send(input)` | Deliver the next queued message to an agent that is waiting |
| `interject(input)` | Give a message to an agent in the middle of a turn, or say that it cannot take one now. Only for a harness with the `mid_turn_input` capability |
| `interrupt()` / `stop()` | Pause the current turn / end the session |
| `status()` | Running, idle, waiting for input, exited |
| `capabilities()` | MCP support, resume support, structured output, input in the middle of a turn |
| `transcript(opts)` | A window of the log the harness keeps of the conversation, as numbered entries (optional) |
| `screen()` | What the agent's terminal shows now, and whether it is the agent's prompt or a dialog (optional) |
| `options()` | The models and effort levels it can be launched with (optional) |
| `in_use(data)` | The model and effort in use, read from what the harness sends at a turn boundary, or found by the adapter itself when `data` is empty (optional) |
| `last_message(data)` | The text of the agent's last reply, read from what the harness sends when a turn ends (optional) |
| `last_output()` | When the agent's terminal last showed anything new, for the check on a stalled turn (optional) |
| `turn_failure(data)` | The kind of error and its text, read from what the harness sends when a turn fails (optional) |
| `waiting_at(data)` | Whether a notification from the harness means the agent waits in its terminal for a person, and at what (optional) |
| `screen_tail()` | The last lines on the agent's screen, to go with a report that it is waiting or has stalled (optional) |
| `signal(event, data)` | Puts a signal of the harness's own into the server's terms (`ready`, `turn_started`, `turn_ended`, `turn_failed`, `notification`), or drops it (optional) |
| `native_session_id(data)` | The harness's own ID for the session, from what its hooks send, for a harness that cannot be given one at launch (optional) |
| `worker_instructions(instructions)` | The rules every worker is given, put another way or said again for a harness whose agents need that (optional) |

**Rules.**

- Every worker gets the Joseph MCP server, so status arrives through `report_progress` and `complete_task` rather than being scraped from terminal output.
- The registry stores `harness` and `native_session_id` per task; resume never crosses harnesses.
- The registry also stores each session's `model` and `effort`, and the adapter passes them at launch and again at each resume. For Claude Code they are `--model` and `--effort`. Claude Code ignores an effort level it does not know and fails on an unknown model only once it is running, which is why the server checks both first.
- Workers run on the host as the user the server runs as, so they have the tools and logins that user already has. They do not run in containers: a container lacks what a project needs and is slow to set up.
- Plan usage (`Joseph.Usage`, the usage panel and `get_usage`) has one source for each window and blends none: Claude Code's documented status line input for Claude's five-hour and weekly windows (every Claude Code agent gets a status line command that saves only `rate_limits`, mode 0600, in its runtime folder); Anthropic's undocumented OAuth usage endpoint for each Claude model's own limit, asked at most every 15 minutes with Claude Code's access token, which is read from `.credentials.json` and never written, refreshed, stored or logged; and `codex app-server` under a supervisor for Codex's windows, started only for a check and stopped after ten idle minutes. The two remote sources are asked only for a reason: every 30 minutes while a session of their harness is working or worked in the last 45 minutes, and when the panel opens, `get_usage` is called or a turn fails on a limit, never within a floor (15 minutes for Anthropic, 10 for Codex) whose end and the time of the last check are kept in `usage_harnesses`. With nothing active nothing is asked, and the figures are shown with their age as idle. A source that reports another account or plan clears that harness's figures. Each sample carries the account and a generation that changes with the account or plan. The usage panel is a non-modal dialog that the chart icon in the header opens over any page (`JosephWeb.UsageComponent`, rendered by the layout and fed by an `on_mount` in the `:device` live_session): anchored under the icon on a wide screen, a bottom sheet on a phone, closed by the icon, Esc, a click outside or its close button, and drawn again while open when a reading arrives.
- Credentials never come from the vault. So far a worker has the logins of the user the server runs as. *Planned:* credentials injected per harness from the host's secrets.
- The harness tells the server where its turns begin and end. For Claude Code these are hooks that run `joseph signal`, which is how the server knows when to deliver the next queued input.
- Input for a Claude Code agent in the middle of a turn is typed into its prompt as one paste and submitted, and Claude Code hands it to the agent at its next step. Before typing, the adapter reads the screen and goes ahead only if the empty prompt is on it. A permission prompt, the question about trusting a folder, any other dialog, or a prompt with text in it holds the input back, because the Enter that submits a message would answer a dialog. The check recognises the prompt and treats everything else as unsafe, so a Claude Code that draws its prompt differently falls back to delivery at the end of the turn.
- Two harnesses are built: Claude Code (`claude-code`) and OpenAI's Codex CLI (`codex`), which is registered when `codex` is installed, unless it is turned off (`JOSEPH_CODEX=0`, `services.joseph.codex.enable`). Sessions in both run side by side, and Joseph in either starts tasks in either. The user's defaults are kept for each harness (`Joseph.Preferences`): a harness for Joseph and one for tasks, and a model and effort for each harness, so a task started in a harness other than the default one gets the choices saved for that harness.
- Codex runs in its terminal UI in tmux like Claude Code, with everything passed as `-c` overrides on its command line: the joseph MCP server (its token and socket passed by name from the agent's environment, with `env_vars`), hooks (`SessionStart`, `UserPromptSubmit`, `Stop`, `PermissionRequest`, and `PostModelRequest` for failures), `developer_instructions`, and trust for the working directory. It is started with `--no-daemon`, so the agent, its hooks and its MCP server stay in the session's tmux and environment, and with `--dangerously-bypass-hook-trust`, since Codex otherwise skips hooks nobody has reviewed in its UI. Codex chooses its own thread ID, so `start` returns a provisional one and `native_session_id` gives the real one from the first hook. A failed turn runs no `Stop` hook; `PostModelRequest` with `status: failed` runs a script that sends `model_failed` a moment later, and `signal` turns it into `turn_failed` once the rollout's `task_complete` for that turn has an error, and drops it while Codex is still retrying. The transcript is the rollout under `CODEX_HOME/sessions`, and the model and effort in use come from its last `turn_context`. Models and efforts come from Codex's own catalogue (`models_cache.json`) unless configured, so the server follows the account's plan. Trust is given to the working directory alone, as `-c projects={"<cwd>" = {trust_level = "trusted"}}`: Codex 0.177 splits a `-c` key at every dot and does not read quotes in it, so `projects."<cwd>".trust_level` never matched and workers stopped at "Trust this folder?". Codex has no notification for a prompt in its terminal, so it implements `screen_waiting` in place of `waiting_at`: the session server's regular check of a session in a turn (every five seconds) reads the screen, and a dialog with numbered answers seen on two checks in a row (`trust_prompt`, `login_prompt`, `approval_prompt` or `dialog`) is reported as `task_blocked`, like a Claude Code notification. Codex workers were seen to answer in the terminal, and inside Codex the joseph tools are nested in its `exec` tool and may be left out of its description. So `worker_instructions` puts a rule before and after the shared instructions, with the calls written out: end each turn with `complete_task`, `request_input` or `fail_task`, and put the result itself in `outcome`. The rule is said again after the brief.
- Agents run without stopping to ask. Claude Code runs in its `auto` permission mode, in which a classifier decides each action. A Codex worker runs in Codex's `workspace-write` sandbox with network access and its files folder and git folder writable, with approvals `on-request` decided by Codex's automatic reviewer (`approvals_reviewer = "auto_review"`); Joseph on Codex runs `read-only`, with approvals `never` and Codex's own tools switched off. A permission prompt that still appears is relayed: a hook runs `joseph permission`, the session waits in `waiting_input`, the user is notified, and the user allows or refuses it in the web app. A request nobody decides expires when the turn ends, the session stops or a day passes, and the prompt is left in the terminal.

## Terminal

The terminal belongs to the task, not to a browser tab. Each worker runs inside tmux on the host; clients attach and detach without affecting the process.

**Server side.** A terminal process per session drives tmux in control mode and feeds output through libghostty-vt, so the server always holds the authoritative screen state. It runs as a separate OS process (port), so a native crash cannot take down the server.

Until libghostty-vt is added (Phase 4), tmux holds the screen state. The terminal process is a control-mode client that starts when the first client attaches. It builds a snapshot from tmux's own record of the pane: the screen with its colours, recent scrollback, the cursor, and the modes a full-screen program has set (alternate screen, mouse reporting, bracketed paste). Output then goes to clients as the raw bytes the program wrote. The pane has one size and every client shows it at that size.

Claude Code's fullscreen renderer works through this path. ghostty-web 0.4.0 does not report the mouse to the program or pass keys outside ASCII, so the web app's own code does both, and it drops the terminal's own answers to a program's queries, which tmux has already given. The web app's code also handles the wheel in place of ghostty-web: it adds the movement up in pixels and scrolls one line for each line's height, as wheel reports to a program that uses the mouse, as arrow keys on the alternate screen, and otherwise in the page's scrollback. Claude Code is started with its own wheel acceleration off (`wheelScrollAccelerationEnabled`), so one report is one line.

- New or reconnecting clients receive a screen snapshot plus recent scrollback, then live output. Attaching is instant even for sessions running for hours.
- Joseph can read any worker's screen as clean text (`read_task_log`, above).

**Client side.** The web client uses [ghostty-web](https://github.com/coder/ghostty-web), Ghostty's parser compiled to WebAssembly behind an xterm.js-compatible API. Code targets that API so the renderer can be swapped: wterm (DOM rendering, worth testing for mobile selection and accessibility) or restty (WebGPU, early) are drop-in candidates.

**Input.** Terminal input respects the *take control* lock from the attach model. What is typed in the terminal goes to the program as keystrokes, at once, and is not recorded. The session page also has a message box, which sends through the session's input queue like any other input: the message is recorded in the log with its sender and device, delivered when the agent is ready for it, and never dropped in silence. Switching sessions only changes the subscription; nothing is torn down or reloaded.

## Self-configuration and safety

*This section is planned (Phase 3) and none of it is built.* So far the user edits AGENTS.md and the host's configuration themselves, the server reads AGENTS.md again for each task, and Joseph can change only schedules, through the schedule tools.

Joseph can reconfigure the whole system on request, through AGENTS.md edits or the config tools, within risk tiers it cannot change on its own.

**Config as code.** AGENTS.md, delegation policy, harness profiles, workspace defaults, interrupt and messaging rules live in the git-backed `config/` folder of the host repository (see [Host](#host-nixos-reference-platform)), validated against schemas that ship with Joseph. `propose_change` validates and dry-runs a change and returns the diff; `apply_change` commits it with reason and origin; the server hot-reloads.

Schedules are the exception: they are files in `vault/schedules/` (see [Messaging and scheduling](#messaging-and-scheduling)). A change to a schedule goes through the same tools, tiers and provenance checks and is recorded in `config_changes`, but it is written to the vault and has no git commit.

| Tier | Examples | Behaviour |
| --- | --- | --- |
| Auto-apply, then notify | AGENTS.md wording, adding or editing a schedule, digest format, default harness | Applied immediately, reported in the next update |
| Needs approval | Concurrency and budgets, interrupt rules, messaging permissions, workspace mounts, new harness tools or credentials | Diff shown; applied after the user approves |
| User only | Removing approval requirements, disabling the audit log, changing who may approve, secrets | Only from an authenticated client UI; never by an agent |

**Approvals** are signed actions from the user's authenticated clients, never a "yes" in text. Text in an email or file claiming approval has no effect.

**Provenance.** Every change request records where its instruction came from. Changes apply only when the chain leads to a message from the user; instructions found in emails, inbox files, web pages or task output can be suggested, never applied.

**Safe apply.** After each change a health check runs (config loads, Joseph responds, schedules parse). On failure the change is rolled back automatically and the user is told.

**Host changes** (packages, services, firewall) are a separate path: Joseph starts a task that edits the NixOS flake and opens a proposal; `nixos-rebuild` runs only after user approval.

## Host: NixOS reference platform

The server runs anywhere, but a dedicated NixOS host is the reference platform because every change to the machine is versioned. The current host is a Minisforum UM773 (Ryzen 7 7735HS, 64 GB RAM, btrfs) named `joseph`.

**One host repository, two apply paths.** Each host has its own private repository, separate from the Joseph source, which it uses as a flake input. It holds both the host flake and the runtime config.

- **Host flake** (changes rarely, applied with `nixos-rebuild`): OS, users, Joseph as `services.joseph.enable = true;` with `services.joseph.paths.*` for data locations, pinned harness versions in `flake.lock`, secrets via sops-nix or agenix.
- **Runtime config** (changes often, hot-reloaded): AGENTS.md, policy, harness profiles, in the repository's `config/` folder. Schedules are not here; they are in the vault. `services.joseph.paths.config` points the service at that folder in a writable checkout of the repository (for example in the user's home), not at the flake's copy in the Nix store, which is read-only and could not take the commits Joseph is to make there (Phase 3).

**Storage.** btrfs subvolumes for `/`, `/home`, `/nix`, `/var` and the vault, mounted with `compress=zstd,noatime`; monthly scrub.

**Recovery.** `disko` declares the disk layout and `nixos-anywhere` installs it, so a replacement machine is one command from the laptop. Data directories are restored from the user's own backups. Each kind of state comes back its own way: the machine from the host flake, the runtime config from the host repository's remote, and the vault, with the schedules, named workspaces and artefacts in it, from whatever syncs or backs it up. The database comes from a backup too, and a server without one starts with no sessions but with its schedules.

**Access.** Network exposure is the user's choice (VPN, firewall, reverse proxy). The server binds the web app to a configurable address, localhost by default. Deploys run from the laptop with `nixos-rebuild switch --target-host joseph`, or, once Phase 3 is built, through an approved proposal from Joseph.

**Restarts and the health check.** The service stops the server alone (`KillMode=process`), so the agents in tmux outlive a restart or an update and their bridges connect again (see [MCP interface](#mcp-interface)). `GET /health` answers 200 with `{"status":"ok"}` when the database answers a query and 503 with `{"status":"unavailable"}` when it does not. It needs no login, tells nothing about the user or the sessions, and is answered ahead of the request log, so a monitor or a deploy script can call it often.

**Dictation.** `services.joseph.dictation` adds up to three units on loopback, `joseph-whisper`, `joseph-whisper-interim` (a small model for live text while the user speaks, unless `interim.enable` is off) and `joseph-llm` (the model of the correction pass, with the default `local` backend), which use the GPU through Vulkan (`hardware.graphics.enable`), or ROCm for `joseph-llm` with `correction.local.rocm`, and fetch their models into the Nix store with fixed hashes. Path units restart `joseph-whisper` and `joseph-llm` when the server sees them give broken output. The host's GPU, an integrated Radeon 680M, gives them its share of system RAM; [dictation.md](dictation.md) has the hardware requirements and the measurements.

**Portability.** The same flake can build Docker images and a compose file for other Linux hosts, or use nix-darwin on a Mac. The NixOS module ships as a flake in the Joseph repository; upstreaming to nixpkgs can come later.

## Tech stack

The server is Elixir/OTP with Phoenix, because supervised processes, PubSub and Presence match the problem directly.

| Concern | Choice |
| --- | --- |
| Session process | One GenServer per session under a `DynamicSupervisor`, located via `Registry`; restarts from its event log. A session whose process crashes is restarted after a pause that grows with each crash, and one that crashes 3 times in 60 seconds is marked `failed` and not restarted, and the open sessions are started again whenever the `DynamicSupervisor` restarts |
| Fan-out to clients | Phoenix.PubSub |
| Who is attached | Phoenix.Presence |
| Persistence | Ecto + SQLite via ecto\_sqlite3 in WAL mode (event log, registry, schedules index); file location configurable, backup left to the user |
| Scheduler, inbox watcher, policy engine, adapters | Supervised OTP processes |
| Terminal | tmux control mode (`tmux -C`) driven by a GenServer, or `erlexec` for a PTY; libghostty-vt in a separate port process |
| MCP server | stdio only, via a joseph mcp bridge over a local Unix socket; hand-written JSON-RPC modelled on existing in-house Elixir MCP code |
| Web UI | Phoenix LiveView for the dashboard, sessions, schedules and settings; config diffs and an approvals page are planned |
| Terminal and voice in the browser | LiveView hooks: ghostty-web over a Phoenix Channel; dictation captures with an AudioWorklet and streams 16 kHz PCM over a Phoenix Channel |
| Speech to text | whisper.cpp's `whisper-server` (Vulkan) as `joseph-whisper.service`, a second one with a small model for live text as `joseph-whisper-interim.service`, and for the correction pass `llama-server` (llama.cpp, Vulkan or ROCm) as `joseph-llm.service`, all on loopback; see [dictation.md](dictation.md) |
| Rich components | LiveSvelte where Svelte components are a better fit (planned; none so far) |
| Time zones | The `tz` package, with the IANA data compiled in |
| Notifications | Web Push to the browser or the installed PWA; the encryption and signing are written on Erlang's `:crypto`, sent with Req |
| Login | One-time links from `joseph login` (QR code by `eqrcode`) and an optional password hashed with PBKDF2 from `:crypto` |
| Policy file | YAML front matter read with `yaml_elixir` |
| Android app | Kotlin and a WebView, built with Gradle in `android/`; AndroidX `activity`, `core` and `webkit` are its only libraries |
| Packaging | A Mix release built by the flake (`nix build .#joseph`), whose `joseph` command also serves agents and `joseph login` |

**Mobile.** The LiveView app is installed on the phone as a PWA and receives Web Push notifications. LiveView needs a live connection and reconnects cleanly. On Android there is also an app that wraps the web app in a WebView (see [Android app](#android-app)), for what a web page cannot reach on a phone.

**Alternative considered.** .NET with Orleans or Akka.NET offers a similar actor model in a familiar stack, but Presence, PubSub fan-out and live UI updates would have to be built by hand.

## Data model

Six core tables in SQLite; the event log is the source of truth and everything else can be rebuilt from it plus config. Five exist; `config_changes` is planned with Phase 3.

| Table | Key fields |
| --- | --- |
| `sessions` | id, kind (coordinator / worker / long-running), name, status, attention, harness, model, effort, model\_in\_use, effort\_in\_use, native\_session\_id, container\_id, workspace\_id, parent\_id, origin (user / server / schedule/\<id> / session/\<id>), priority, progress (off / important / all, or empty to follow the setting), config\_version, pr\_url, created\_at, started\_at, ended\_at, archived\_at, cleaned\_up\_at |
| `events` | session\_id, seq, type, sender, device, chain\_id, hop, payload (JSON), inserted\_at |
| `inputs` | session\_id, seq, sender, device, idempotency\_key, body, state (queued / sent / delivered / cancelled / undelivered) |
| `workspaces` | id, type (repo / scratch / named / none), path, repo, branch, lane (direct, or empty for the branch lane), vault\_path, ttl, promoted\_at, removed\_at |
| `artefacts` | id, session\_id, workspace\_id, path, vault\_path, kind, summary |
| `config_changes` (*planned*) | id, files, diff, reason, origin\_chain, tier, status (proposed / approved / applied / rolled\_back), approved\_by, git\_sha |

The session of kind `coordinator` is Joseph's, and its name is `coordinator` too, which is what `session: coordinator` in a schedule refers to.

Supporting tables: `schedules` (id, version, next\_run\_at, last\_run\_at, last\_session\_id, last\_outcome, failure\_count), which holds what the scheduler works out for each file in `vault/schedules/` and nothing of the schedule's definition. *Planned:* `approvals` (request, resolved\_by, device, signature). Memory has no table: it is the files in the vault (see [Memory](#memory)). Nor has the history of conversations: it is Joseph's sessions and their events (see [Conversation history](#conversation-history)).

Choices made in the web app: `preferences` (key, value), which holds the harness chosen for Joseph and for tasks, the model and effort chosen for each in each harness (keys such as `delegation.default_model:codex`), the progress level (`progress`) and the memory switch (`memory`, `off` when memory is off).

Login and notifications: `devices` (id, name, token\_hash, method (link / password), last\_seen\_at, revoked\_at, time\_zone, time\_zone\_at; the last two are the zone the browser last reported and when), `login_links` (token\_hash, code\_hash, expires\_at, used\_at), `credentials` (the password's hash, salt and iteration count; one row at most), `push_subscriptions` (id, device\_id, endpoint, p256dh, auth) and `push_keys` (the server's push key pair; one row at most). These are not rebuilt from the event log.

Plan usage: `usage_harnesses` (harness, account, plan, changed\_at, allowed, errors, generation, not\_before, polled\_at) holds each harness's account and the last error of each source; `usage_windows` (harness, window, label, model, minutes, percent, resets\_at, observed\_at, source) the current figure of each window, which is what the page shows; and `usage_samples` (harness, window, model, percent, resets\_at, observed\_at, source) every reading, kept for 30 days for the burn rate of later phases. A change of account or plan clears the harness's windows.

Stashed drafts: `drafts` (id, body, device, inserted\_at) holds messages the user began in the web app's conversation and put aside. There is one user and one conversation with Joseph, so there is one list, shared by every device. A draft does not belong to a coordinator session, because resetting the conversation makes a new session and the user's unsent text should stay. A draft is not an event and is not rebuilt from the log: nothing has been said to any session until it is sent. A draft is only taken back into an empty message box, so taking one never has to stash what was being typed: the web app offers the list of drafts while the box is empty and the stash button while it has text, one button at a time, and the server refuses a take from a browser that does not say its box is empty.

Attachments: `attachments` (id, session\_id, name, stored\_name, content\_type, size, device, inserted\_at) records each file the user attached to a message. `session_id` is the session the message went to, which is the only session that may pass the file on. The file is in the uploads location and not in the database. The `input_queued` event of the message has the same facts, so the table can be rebuilt from the log.

The `container_id` column of `sessions` is unused, since workers do not run in containers.

**Session status values:** `queued`, `starting`, `running`, `waiting_input`, `idle`, `completed`, `failed`, `cancelled`, `archived`.

## MVP scope and roadmap

The MVP proves one loop end to end: "Fix AlbaTicket ticket X and run the e2e tests" is delegated, tracked and reported back, with the session reachable from two clients at once.

1. **Phase 1: core loop (MVP)**
   - Phoenix app with session GenServers, event log and input queue in SQLite
   - MCP server (task and worker-reporting tools, and `notify_user` so Joseph can answer) over stdio
   - Claude Code adapter in tmux on the host; `repo` and `scratch` workspaces
   - Joseph's session with AGENTS.md front matter enforced for `reuse`, `when_busy`, `max_concurrent`
   - LiveView dashboard and session view; ghostty-web terminal with multi-attach
   - NixOS module `services.joseph`
   - Login by terminal link or optional password; permission prompts relayed to the user
   - Web Push notifications in the browser and an installable PWA
   - *Exit:* the loop above works, survives a server restart, and resumes in the right harness
   - *Status:* built. The exit test passed once by hand in development on 2026-12-08 and has not been recorded as run on an installed service.
2. **Phase 2: everyday use**
   - Scheduler and schedule files; `ops` long-running session; inter-session messaging with guardrails
   - Vault with configurable paths and inbox events; `named` workspaces and artefacts
   - Digests; approvals UI; `ask_user`; Presence
   - Memory for Joseph and for each repository (see [Memory](#memory))
   - *Exit:* a week of daily use with scheduled runs and no lost sessions
   - *Status:* built: the scheduler, schedule files and their tools and page, the vault, `named` and `none` workspaces, `promote_workspace`, the artefact store, memory, the history of conversations, and Presence as far as notifications use it. Not built: the `ops` session, inter-session messaging, inbox events, digests, the approvals UI and `ask_user`.
3. **Phase 3: self-configuration**
   - Config tools, risk tiers, provenance tracking, health check and auto-rollback
   - Host changes proposed by Joseph as flake PRs
   - *Status:* not started.
4. **Phase 4: breadth**
   - Second harness (Codex or Gemini CLI) to prove agent-agnosticism; another harness for Joseph itself
   - Email, calendar and AlbaTicket event sources; voice (push-to-talk) and presence signals
   - Server-side libghostty-vt snapshots; a native mobile app
   - *Status:* the second harness is built: OpenAI's Codex CLI (`codex`) was added on 2026-12-11, for workers and for Joseph itself (see [Harness adapters](#harness-adapters)). The Android app was started ahead of the rest on 2026-12-09 (see [Android app](#android-app)): its wrapper is built, and notifications, voice with push-to-talk, location, Health Connect and the adb status are planned in issues #51 to #56. Dictation in the message box was started ahead of the rest on 2026-12-10 ([#70](https://github.com/garth/joseph/issues/70), [dictation.md](dictation.md)): speech to text on the server, with a correction pass and live text, which push-to-talk in #52 is to share. Nothing else here is started.
