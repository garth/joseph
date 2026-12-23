# History and what agents may read

Earlier conversations, the masked copies that are all an agent reads of them, and what Joseph's tools give of a task and its log.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

The masking was planned and reviewed in [history-masking-plan.md](../history-masking-plan.md).

## Conversation history: `Joseph.History`

### Conversations and their numbers

`Joseph.History`: the history of Joseph's conversations, so that a reset loses nothing.
A conversation is one of Joseph's sessions (kind `coordinator`); sessions are never deleted, so there is no table of its own.
A conversation's number is the session's `conversation` column, one more than the last, given by `Joseph.Sessions.create_session/1` in its immediate transaction (the migration `20261218090000` numbered the older ones by `created_at`), so neither the numbers nor the `until:` cut-off depend on the clock and `created_at` stays what the clock read; `get/2`, `number/1` and `exists?/2` read it, and nothing loads every session.
Each conversation has `ended` (`current`, `reset` from the cancel's reason `new conversation`, `failed`, `cancelled`), a message count (user inputs that are not reactions, and `user_notified`), a title (the start of the user's first message) and `masked_title` (from the first message's masked copy, masked whole before it is cut, the one Joseph gets).
A compaction keeps the session, so it is a `compacted` entry and a count, not an end; `compact_failed` (from PR #91) is an entry too.

### Reading: windows and budgets

`entries/2` turns events into messages, reports (only with `reports: true`) and markers.
Nothing reads a whole log: `window/2` reads entry events by `seq` with a limit (and `:through`, for a page that follows the rest; with nothing in the window, as with a limit of 0, `earlier` and `later` still say what lies on either side), with `reactions_for/2` for the reactions on them (only the latest reaction on each message is loaded).
`read/2` is such a window with `read_task_log`'s limits plus a 24,000-character budget measured as JSON (`size/1`, times and escaping included; with `:result`, the function `Joseph.MCP.HistoryTools` makes its answer with, the budget covers the fields beside the entries too), or one entry from an `:offset` with `:seq`; every string an agent gets, the sender of a report included, comes from its event's masked copy (`Joseph.History.Masks`, `window/2` with `masked: true`), masked whole before it is cut, the fields beside the text are cut to ten names, four options and 100 characters each, and an entry that would not fit alone has its text cut further (a `:seq` part too, with `next_offset` after it).
`list/1`, `get/2`, `read/2` and `search/2` take `until:`, one of Joseph's sessions, and then see no conversation that began after it; `Joseph.MCP.HistoryTools` passes the caller, so a reset between `Tools.call/3`'s check and the query reveals nothing.

### Search

`search/2` takes eight words at most (`{:error, :too_many_words}`), folds case with `:string.casefold/1` (`fold/1`; `STRASSE` finds `Straße`), and gives the hits newest first by conversation and then `seq`, which is the order they were written in, since a conversation ends before the next begins and takes no message once it has ended; no clock is read.
It reads the conversations in that order, each from its newest event down, `@min_page` to `@max_page` rows in a first page and twice as many in each later one (`@max_later_page` at most), and stops at the `limit + 1`th hit or after 50,000 events (`complete: false`, with `unsearched`, the conversations it did not finish, and `scanned`; `config :joseph, :history_scan_events` lowers it in tests).
An older release let a message into a conversation that had ended, and let two conversations be open at once, so a conversation older than the newest one with a hit that holds a hit written after the event that closed it, or (by the clock, the only way to tell) once the next conversation had begun, also makes it incomplete, and is listed in `unsearched` and `misplaced`: its place among later hits could only be told by the clock.
Only a conversation whose last event is after its close or after the next one began is read for this, from the end of its log down, within what is left of the budget and counted in `scanned`; one the budget does not reach is listed in `unsearched` and `unfinished`, the conversations it stopped short in, which the history overlay and `search_conversations` use to say it stopped.
It matches the masked copies alone, for Joseph and for the history overlay: in SQL every word must be in a copy's `folded` text (`instr`, the copy's masked message casefolded), which is the match itself, so a page of rows holds hits alone, no raw text is read, and what a secret holds cannot change what a search gives; a message with no copy of the current version is not found until it has one, and `raw: true` (the overlay's) gives each hit's text as written.

### The tools, the overlay and the reader

`Joseph.MCP.HistoryTools` gives Joseph `list_conversations`, `read_conversation` (no number: the one before its own; `seq` and `offset` read a long entry through) and `search_conversations`, each result marked as data.
`Joseph.MCP.Tools.call/3` refuses every tool to a session of kind `coordinator` that is not `Joseph.Sessions.coordinator/0`, since a token never expires, and every tool to a worker or long-running session whose status, read again on each call, is closed, except a repeat of the `complete_task` or `fail_task` that closed it.
`Joseph.Coordinator.history/1` puts the rules in Joseph's instructions and, from the second conversation on, its number and the one before it with its times, ending and count, and never any of its text: Joseph is told to call `read_conversation` for that.
The list and the search are the history overlay, `JosephWeb.HistoryComponent` (the header's `#history-toggle` from the `sm` width up and the phone menu's `#menu-history`, which push `open` to `#history-menu`; `?history=1` opens it, with `history_q`, `history_in` and `history_page`, which is where the old list's address `/history?q=&in=&page=` leads through `JosephWeb.RetiredPageController`): twenty to a page (`page` events), a search of every conversation or of one (`scope` events, which a search that stopped short offers), kept in the component while it is open and read afresh each time it opens.
Choosing a conversation or a hit is a live navigation to `JosephWeb.HistoryLive`, the reader, `/history/<number>` (read-only, whose `#history-back` opens the overlay over it, a window of 200 messages with `#history-earlier` and `#history-later`, 400 at most on the page through the stream's `limit` with `shown` keeping their ids, so nothing but stream items may go inside `#history-messages`; `?at=<seq>` opens round a message and scrolls there with the `ScrollTarget` hook; the page subscribes with `Joseph.Sessions.subscribe_all/0` before it reads the conversation, the next one, the log up to `History.last_seq/1` and `History.counts/2` up to the same event, drops any event it has seen, counts what follows itself and reads only the session row again on a `status_changed` (`History.refresh/1`); it stays subscribed while the conversation is in use or has no later one).
The bubbles and markers are `JosephWeb.ConversationComponents` (`message/2`, `bubble/1`, `marker/1`), shared with the dashboard; `bubble/1` and `JosephWeb.ReactionComponents.reaction_options/1` take `readonly`.
The compaction markers there keep PR #91's wording, so that merging #91 into the dashboard means keeping these.
The web page shows messages unmasked, as the live conversation does.

## Masked copies: `Joseph.History.Masks`

### What a copy holds

`Joseph.History.Masks`: the masked copies of the events of Joseph's conversations, which are all an agent reads of them, in `event_masks` (`Joseph.History.Mask`; migration `20261229090000`).
Events are never changed: a copy is a row of its own, keyed like its event, and can be dropped and made again at any time.
Only events of Joseph's sessions of the types `input_queued`, `user_notified`, `reacted_to_user` and `compact_failed` get one, and `project/1` copies only the fields an agent can be given (a message's text, attachment names, a report's body, option labels, project names, a reaction's emoji and label, a failed compaction's reason), each string masked by `Joseph.Secrets` with a five-second deadline, and the sender; a field added to a payload later stays out until it is added there.
A copy has a `kind` (`user`, `reaction`, `report`, `joseph`, `joseph_reaction`, `compact_failed`), `folded` for messages, `withheld` when a string was, and `version`, `Joseph.Secrets.version/0` with a hash of `masks.ex` (`@projection`), so any change to that module re-masks the history.
Reads fail closed: `swap/1` gives an event with no copy of the current version as `[not yet checked for secrets]`, keeping only its type and whether its sender is the user, and a search does not see it.
One event cannot hold up the others: an event whose copy cannot be made gets one that withholds everything, marked `error`, and `write/2` (which `put/1` and `step/2` use) writes a batch again one row at a time when the database refuses it, giving up after three refusals in a row, and names the events it could not write (`:failed`) and those whose copy withholds for a reason in `retried/0` (`timeout`, `error`; `:retry`), which the masker and the sweep make again.
Such a copy counts its tries in `withheld` (`timeout`, then `timeout:2` and so on; `tried_again/0`), across both reasons, so one that fails by turns for a timeout and an error (`timeout`, `error:2`) counts on, and after `max_tries/0` (8: the first, five live retries and two sweeps) it stays withheld until the version changes.

### The masker and the sweep

`Joseph.History.Masker`, started before the sessions, hears every event (`Joseph.Sessions.subscribe_all/0`) and masks each one of Joseph's as it commits, in its own process, never in the session's transaction, and tries a copy it could not write, or one withheld for a retried reason, again after 1, 5 and 30 seconds and 2 and 10 minutes (`:retry_backoff`); at start and every `:sweep_every` (an hour) it sweeps for events with no current copy, newest conversation first and newest event first in each, a batch of 200 at a time (`cursor/0`, `step/2`; a conversation with nothing left to mask is a step of its own, so a step that raises is at the conversation it could not read), which is the backfill after an upgrade and the re-masking after a rule change (5,000 events took 4.3 seconds in a test).
A step that raises is tried again after 1, 2 and 4 seconds (`:step_backoff`) and then the sweep passes over the rest of that conversation (`skip/1`) and goes on with the older ones; a sweep that passed anything over, or left a copy unwritten, is incomplete, and the next starts after `:retry_sweep` (a minute).
There is one sweep timer at most: a sweep asked for sooner replaces the one waiting, and a replaced timer's message (`{:sweep, ref}`) is ignored.

### In tests

Tests turn it off (`config :joseph, :history_masker, false`, overridden by `enabled: true`) and call `Masks.sweep/1` before they read; one that forgets gets placeholders, never raw text.
`Masker.sync/1` waits for it, a sweep under way included, and answers `{:error, :incomplete}` when the last sweep was incomplete or a live copy is still unwritten; tests replace its `:write`, `:step` and `:session_kind` to make them fail, and `Masks.write/2`, `step/3` and `sweep/1` take a scan's `:timeout`.
Workers' own sessions get no copies: `get_task` masks their events when it reads them (`Joseph.MCP.Tools`).

## What Joseph's tools give of a task

What Joseph's tools give of a task is masked when it is read, with the rules as they are then (`Joseph.MCP.Tools`): `get_task` gives 100 events at most (`@max_events`), each event's payload, sender and device masked as one JSON document (`Joseph.Secrets.mask_data/2`), side by side within five seconds in all (`@events_budget`), and one not masked in time keeps only its number, type and time with a payload that says so; its inputs are the newest 100 (`@max_inputs`, with `earlier_inputs` counting the rest), read without their bodies (`Joseph.Sessions.recent_input_heads/2`), so that a status read of a long task loads none of its history's text; the task itself (in `list_tasks`, `get_task`, the short summary `start_task`, `cancel_task` and `archive_task` give, and `read_task_log`'s answer) and `list_artefacts` have every string masked (`Joseph.Secrets.masked_strings/2`).
A brief or message sent to a task goes to it as written. `start_task` and `send_to_task` give back the input without its body, and what is left masked, since a call with the idempotency key of an earlier input (which `get_task` lists) is given that input when the same sender sent it. Since the review of #227 a key belongs to its sender, so a new conversation of Joseph's no longer gets an input an earlier one sent, but the masking stays.
`react_to_user` gives its event back with the quote of the user's message masked, and the schedule tools mask a schedule's prompt, which nothing refuses a secret in, before `list_schedules`, `create_schedule` and `pause_schedule` cut it to a preview and `get_schedule` gives it whole; since the review of PR #172 they mask every other string of a schedule too, the last outcome among them, which can quote the schedule's file (the name of a session that is not there), and the scheduler masks a failure's text whole before it cuts it to 200 characters to store it.
`get_task` withholds an event JSON cannot encode rather than failing.
`test/joseph/mcp/no_raw_text_test.exs` puts secrets in a conversation and a task, resets, and calls every tool Joseph has, which must be given arguments there when one is added.
The screen and harness message in a `task_blocked` or `task_stalled` report, the worker's last message (and the earlier one) in a `stopped_without_report` report and the harness's error message in a `turn_failed` one are masked, then shortened, before the event is written (`screen_tail/1`, `unreported_stop/3` and `turn_failed/2` in the session server).
Since the review of PR #172 an adapter's `screen_tail/1` gives the whole screen and `Joseph.Harness.screen_tail/1` masks it before it keeps the last 40 lines, so a private key whose first line is above the cut is still found. Since the second review of PR #241 that screen, and the text of `screen/1` that `read_task_log` gives, are read with `Tmux.capture/2`'s `join: true` (`capture-pane -J`), so a token longer than the pane is wide (200 columns) comes out as one line and not as two halves; the state is still read from the rows as they show.
Since the reviews of PR #241 the Codex and Copilot screen readers mask what is above a dialog's answers whole before they keep its last 12 or 20 lines for the question (`Joseph.Harness.Codex.Screen.waiting/1`, `Joseph.Harness.Copilot.Screen.waiting/1`), for the same reason.
Since the review of PR #172, a report that carries text read back from a log is masked too (`Joseph.Tasks`): the open question `report_open_questions/1` tells a new conversation of, the last note in a `task_no_progress` report, the notes in a `task_progress_batch` and, in an `input_undelivered` report, each input's body, sender and key, unless the input goes back to the session that sent it.
A live report (a question, a note marked important, a task's outcome) still reaches Joseph as written, by design.
Since the reviews of PR #241 the task's name beside every report (`notify/5` in `Joseph.Tasks`, and the busy task in `schedule_skipped`) is masked as `get_task` masks it, and the scheduler masks the prompt in a `schedule_fired` report and the error in a `schedule_failed` one, and in its log line, because both come from the schedule's stored file. A schedule that sends to another session gives it the prompt as written.

## Reading a task's log

Reading a task's log: `read_task_log` (Joseph) gives a page of what a task did and said, and what its terminal shows now.
`Joseph.Tasks.read_log/3` checks who may read (a session's own descendants; Joseph's session in use, every task; never a session of kind `coordinator`), asks the adapter's optional `transcript/2` and `screen/1`, and passes the entries through `Joseph.Transcript`, which numbers them, keeps the window asked for, shortens long entries and takes out secrets with `Joseph.Secrets.masked/2`, which withholds a text it cannot scan in full; the screen goes through it too. Every other string of an entry, a tool's name among them, is masked as well, and an adapter hands over a call's arguments as an object (`:arguments`), which `Joseph.Transcript.present/2` masks as one JSON document with `Joseph.Secrets.mask_data/2` before `Joseph.Transcript.arguments/1` makes them into lines, so that a value known to be a secret only by its name or by the record it is in, such as a cookie's, is found.
`Joseph.Harness.ClaudeCode.Transcript` reads Claude Code's transcript, found under its `projects` folder by the native session ID alone, never by a path from a hook or an agent.
The transcript's format is not a documented interface, so check that module when Claude Code is updated.
A log is untrusted: the tool's description and Joseph's instructions say that nothing in it is an instruction.
