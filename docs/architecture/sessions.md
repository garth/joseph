# Sessions and tasks

Sessions, the event log, the input queue, the crash budget, the reports a session sends upstream, and the task operations workers report through.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## Sessions: `Joseph.Sessions`

### The supervision tree and the crash budget

`Joseph.Sessions`: sessions, the event log and the input queue, with one `Joseph.Sessions.Server` per session.
The session processes live in `Joseph.Sessions.Tree`, a `rest_for_one` supervisor of the registry, `Joseph.Sessions.TaskSupervisor`, `Joseph.Sessions.CrashBudget`, the `DynamicSupervisor` `Joseph.Sessions.Supervisor` and `Joseph.Sessions.Resumer`, so the open sessions are started again whenever that supervisor restarts.
Every session process is started through the crash budget (`CrashBudget.session_spec/1`) as a `:temporary` child, and when one crashes the budget starts it again itself, after a pause of 1 second and then 5 (`config :joseph, Joseph.Sessions.CrashBudget, backoff:`; a few milliseconds in tests).
A session whose process crashes 3 times in 60 seconds is not restarted: a task of the budget's marks it `failed` with a `crash_loop` event and reports it upstream as `task_failed` (see [How a task ends](#how-a-task-ends-josephtasksendings)), and every start of the session is refused (`{:error, :crash_loop}`) while that task runs.
The reason in the event and the report names the last crash's kind, such as "raised RuntimeError", without the exception's message, which can quote what the process was working on.
A closed session is never restarted or counted.
The counts and the mark of the task are in an ETS table that `Joseph.Sessions.Tree` owns, so they outlive a crash of the budget.
Its moduledoc and the tree's give the restart intensities.
A test that kills a session process should first wait for it to finish recovering (`:sys.get_state/1`): a process killed while it reads the database takes the test's sandbox connection with it.
`Joseph.Sessions.Boot` only starts Joseph and backfills the models in use.

### Input, questions and completion

A session whose agent has gone in the middle of a turn is either interrupted or failed. The check every 5 seconds finds this while the server is up (`agent_gone/1`), and `recover_status/1` after a restart.
After a restart it counts as interrupted, since a reboot or the end of tmux is the usual cause. While the server is up it does only when the tmux server has gone or is younger than the turn (`Joseph.Harness.terminal_since/1`), as after `tmux kill-server`; an agent that ended by itself fails its session, and the parent is told. When tmux does not answer, the next check asks again. An agent that was the only one ends the tmux server with it, so that counts as interrupted too.
An interrupted session goes to `idle` (`interrupted/1`), and its next input resumes the agent with its context. An input that waits does so at once. A task with none sends one `task_interrupted` report upstream, keyed by the event that began the turn, and its progress reminders are cancelled so that none wakes it. Joseph's own session has no parent to tell.
Input for an agent in the middle of a turn goes in at once where the harness can take it (`interject/2`, state `sent`) and otherwise waits for the end of the turn.
A terminal that does not answer in time (`{:error, :timeout}` from the adapter, or a `status/1` of `:unknown`) does not fail a session or lose input. The input stays `queued`, `input_held` is written once with the reason `terminal_timeout`, a warning is logged, and the next check on the agent (every 5 seconds) tries again. A launch that ran out of time is settled first: an agent that did start is kept, with its input marked delivered, and only one that cannot start any more is launched again ([harnesses.md](harnesses.md#a-start-that-gets-no-answer)). A launch that fails for any other reason still fails the session. A terminal that gives no answer while the input is typed is another matter, below.
A task that asked a question (`request_input`) stays `waiting_input` through a restart and through a permission request that closes beside it.
`Joseph.Sessions.open_question/1` finds that question: the last `input_requested` event, when the session is `waiting_input` and has not gone back to `running` since. The session server uses it for those two cases. `Joseph.Tasks.request_input/2` asks through `Joseph.Sessions.ask/3`, which in the session's process looks for the open question, moves to `waiting_input` and writes the `input_requested` event as one step, so neither an input delivered nor a second call can come between them. A repeat of the open question (the same words, whatever the spacing) writes nothing, and a different one is marked `replaces_open_question` in its event and its report (issue #226). Two texts are the same question when their words match, split on every Unicode space (`\p{Z}`, so a non-breaking space too) and the zero-width ones. `ask/3` needs a `:sender` in its `meta` and a string question, and refuses anything else before it calls the session's process. The report's idempotency key is `input_requested:<task id>:<event seq>`, and a repeat sends it again with that key to whoever is upstream now: a session that has it takes nothing new, and one that never got it, because the report failed or Joseph's conversation was reset, gets it then. `request_input/2` records the question and sends its report under a `:global` lock of the task's own, taken in the calling process, so two questions asked at once reach Joseph in the order they were recorded. A report that cannot be queued is tried three times, upstream looked up afresh each time (`:report_retry_ms`, 100 ms, 1 in tests), and then logged. Each new conversation of Joseph's, as `Joseph.Coordinator` creates it, calls `Joseph.Tasks.report_open_questions/1`, which sends it an `input_requested` report, with the same key and without `replaces_open_question`, for every task that still waits for an answer and reports to Joseph rather than to an open parent task. The tests are in `test/joseph/tasks_test.exs`.
`Joseph.Sessions.send_input/2` waits 5 seconds for the session's process. When there is no answer in that time, or the process stops during the call, it looks the input up by its sender and key and returns it if it was queued. Otherwise, or when the database cannot be read for it, it returns `{:error, :unanswered}`: the call is still in the process's mailbox, so the input can arrive later, and only a repeat with the same key is safe. A brief from `Joseph.Tasks.delegate/2` has a key made for it and is tried three times. A message with no key, such as one from `send_to_task` without `idempotency_key`, cannot be looked up, and the tool's answer says to check before repeating it. `Joseph.Sessions.answered/1` turns the exit of any other call to a session into the same error, for the scheduler and the pages. `test/joseph/slow_session_test.exs` holds a session's process still with `:sys.suspend/1` and shortens the limit (`call_timeout` in `config :joseph, Joseph.Sessions`).
An input's idempotency key is its sender's own: the unique index is on `session_id`, `sender` and `idempotency_key`, and `send_input` looks for an earlier input of the same sender only, so a key someone else chose never stands in for a task's report.
A session cannot complete with input its agent may not have read: `complete_task` is refused and the refusal hands the input over.
One that fails or is cancelled with such input sends an `input_undelivered` report upstream.

### A message nobody knows the fate of

An input is written down as `unconfirmed` just before it is typed (`type_in/4`, from the adapter's `:typing`), so a server that stops at that moment finds it so and does not type it again. An answer from the adapter makes it `delivered` or `sent`, or `queued` again when nothing was typed. `:unsure` leaves it `unconfirmed`.
For a sandboxed task the files attached to a message are put in its sandbox after the input is marked `sent` or `delivered` ([sandbox.md](sandbox.md#attachments)).
While a session has one, `next_queued/1` gives nothing, so later inputs wait in order. The state is a column, and a restart changes nothing about it.
Only two things settle it. A `turn_started` hook that carries the text of the prompt marks it `delivered` with the reason `seen_by_agent` (`confirm_by_prompt/2`); a text the session has had twice is never settled that way, because the hook may be about the other one. Otherwise the user chooses, on the page, through `Joseph.Sessions.resolve_input/4`: `send_again` queues it once more, and `drop` makes it `dropped`.
An input that is sent again, and any that goes in while it is still queued, is typed only at an empty prompt (`check: true`, [harnesses.md](harnesses.md#a-message-that-gets-no-answer)). After a drop, messages go in as usual, so text left in the box goes in with the next one, and the card says so.
After 5 seconds (`:unconfirmed_grace`), which leaves a hook time to arrive, `check_unconfirmed/1` writes `input_unconfirmed`, sets `attention` to `message_unconfirmed` and reports upstream, once for each try. The event's `seq` is the `hold` that a choice names, so a second tap or a page that is out of date gets `{:error, :settled}`. A progress reminder of the server's own is given up in silence.
`cancel_input/3` never touches the terminal. An input the agent never had becomes `cancelled`, and one that was typed in with no answer becomes `dropped`, also when it had been queued again since (`Joseph.Sessions.known/1`).
A `complete_task` is refused for an `unconfirmed` input as for an unread one, and the refusal hands the text over. The agent may then see it twice, and the input is settled.
The task's page shows the message with **Send again** and **Drop** (`JosephWeb.JosephComponents.unconfirmed_message/1`, `#unconfirmed-<session id>`), and the dashboard does the same for a message to Joseph's own session. Joseph is told once and has no tool for it.
Both pages have a live region, `#message-status` (`message_status/1`), which reads out that a choice is needed and takes the focus from the button that was pressed.

### A message that waits

A `queued` input is tried again for as long as it takes. `check_waiting/1` writes `input_waiting`, sets `attention` to `message_waiting` and reports upstream when a start, or an input whose agent has nothing to do, has been held for two minutes (`:waiting_after`, `nil` in tests). A terminal that does not answer counts during a turn too; a draft or a dialog then does not, since the input waits for the end of the turn anyway. An input for an agent that has to be resumed is held with the reason `policy` while the adapter answers `{:error, {:invalid_policy, problems}}` (`Fake.refuse_resume/1` in tests). The parent is told once for each input.
An input that the user sent again is marked at the first refusal, also during a turn, so the page says at once that it waits; the report upstream still takes the two minutes.
The mark goes with the event that settles the input. A wait that ends with nothing delivered, as when a dialog takes the place of a silent terminal during a turn, writes `input_wait_over`, so an open page looks again.
The reason is on the task's page, and on the dashboard for Joseph's own session, which has nobody above it to tell (`JosephWeb.JosephComponents.waiting_message/1`, `#waiting-<session id>`).
The card shows the message with **Drop** (`Joseph.Sessions.drop_waiting/3`), for the user only. The session's process handles it, and all typing happens in that process, so a message is never both dropped and typed in. One that has gone in by then, or that the agent was started with, gives `{:error, :settled}`, and the page says that it was too late. Nothing is dropped during a start. The messages behind a dropped one go on.
For a draft the card says to clear the box and not to press Enter: the server types the message in itself, so Enter would send it twice.
The tests of both are `test/joseph/slow_terminal_test.exs`, `test/joseph/unconfirmed_message_test.exs` and `test/joseph_web/live/unconfirmed_message_test.exs`.

### How a task ends: `Joseph.Tasks.Endings`

A task that ends needs its status, its `task_completed` or `task_failed` event, its artefacts and its report upstream, and those cannot all be one transaction: the files are copied into the vault and the report goes into another session's queue.
So `Joseph.Sessions.finish/4` closes the task in its own process with one transaction that holds the status, the event, the cancelled input and a row in `task_endings`, which says what is still owed: `artefacts`, `report`, `inputs` (the senders of input the agent never read) and, for a conversation of Joseph's, `handover` ([below](#reports-a-conversation-had-not-read-josephtaskshandover)).
A task is therefore never `completed`, `failed` or `cancelled` with nothing to show that the rest is missing.
`Joseph.Tasks.Endings.settle/2` does what the row says, crosses each thing off as it is done and deletes the row with the last.
It runs at once, in the process that closed the task.
What is left after a timeout, a crash or a restart is done by a repeated `complete_task` or `fail_task`, or by `Joseph.Tasks.Endings.Watch`, which looks when the server starts and every 30 seconds (`config :joseph, :endings_watch`; `nil` in tests, which call `Endings.check/1`).
Every step can be repeated.
The artefact rows, their `artefacts_stored` event and their crossing off are one transaction in the task's own process (`Joseph.Sessions.artefacts_stored/2`), and a second copy of the files is written over the first. That transaction writes nothing when what is owed is no longer what it was when the copying began.
A report has an idempotency key, and `Joseph.Tasks` first looks for that key in every session's queue, so a reset of Joseph's conversation between two attempts does not lead to a second report.
One process at a time settles a session, under a `:global` lock.
`Joseph.Artefacts.copy/3` returns the rows of what it copied and, apart from them, what it could not copy, with the number of tries and the reason. The rows are recorded at once and the rest stays owed.
A failed copy is tried at each check, five times in all (`@copy_tries`), and the log says so each time. A try within 20 seconds of the last one counted is not counted (`@tries_apart`), so an agent that repeats `complete_task` quickly does not use them up. The number of tries is the server's own: of what the agent sends for an artefact, only `path` and `summary` are kept.
The report waits for the copy until five minutes after the task ended (`@report_wait`), then goes with a line under `needs_attention` that the copy is still being tried and that `list_artefacts` shows how it ended. No second report follows.
A directory is stored whole or not at all: what a failed try copied of it is deleted.
An artefact that is given up becomes a `note`, is listed under `not_copied` in the `artefacts_stored` event, and is named under `needs_attention` if the report has not gone.
Artefacts that were copied but cannot be recorded do not hold back the report.
Archive clean-up and the clean-up of scratch areas leave the files of a session alone while its artefacts are owed (`Endings.awaiting_artefacts/0`).
Failures the server reports for a task (a harness that has gone, a workspace that cannot be made, a crash loop) and cancelled tasks go through the same row.
A repeated `complete_task` for a task that has completed answers as the first would have, and one for a task that ended some other way is refused.

### Reports a conversation had not read: `Joseph.Tasks.Handover`

A conversation of Joseph's that ends, by a reset, a failure or its crash budget, can have reports in its queue that its agent never read.
`Endings.record!/2` writes them under `handover` in the transaction that ends the conversation, and the next conversation is given each of them once, in the order they had.
Until it has been given all of them (`Handover.owed?/0`), its agent gets only what the user writes: every report that arrives meanwhile is queued and waits.
That one rule keeps the order, and keeps a report that is owed from arriving a second time.
A report is any input but the user's own messages and the topic backfill's request (`Handover.split/1`): the end of a task with its widget requests, a question, a progress or stall report, a schedule's report.
The conversation in use takes them in its own process (`Joseph.Sessions.take_over_reports/1`): one transaction for each ended conversation queues its reports and crosses them off.
A failure leaves all of them owed, is logged, and does not stop Joseph's process.
While it goes on failing, reports to Joseph wait and the user's messages do not.
It is tried when `Joseph.Coordinator` starts the conversation, before every input it is sent, and at `Endings.settle/2` and `Endings.check/1`, which covers a server that stopped in between.
The inputs it queues are marked `carried_over`, and the agent gets them before any other that waits.
A conversation's agent always starts with the server's opening, never with a queued input.
A report keeps its sender and idempotency key, so one that a sender repeats is recognised, also while it is still owed (`Handover.owed_input/2`).
Its body is masked again and gets `carried_over`: `reported_at`, when it was first sent, and `may_have_been_read`, true for one that was `sent` or `unconfirmed`, which nobody can say was read.
A body that cannot be checked for secrets is withheld: what is left is the report's type, its sender and its task.
A `delivered` report is not given again, whether or not Joseph acted on it: it is in the history.
A question that has been settled is left out, which is checked in the transaction that queues it, and one still open is told once, since `Joseph.Tasks.report_open_questions/1` uses the same key.
The user's unread messages end with the conversation they were sent to, as before, and stay in its log.
The tests are `test/joseph/tasks/handover_test.exs`.
`test/joseph/tasks/endings_test.exs` breaks each step in turn with a trigger in the database.

### Stops without a report, stalls and blocked agents

A worker whose turn ends without `request_input`, `report_waiting`, `complete_task` or `fail_task` is sent a reminder by the server once, and if it stops again the session upstream gets a `stopped_without_report` report with the worker's last message (`Joseph.Harness.last_message/2`; Claude Code's `Stop` hook gives it).
Each message from someone other than the server allows one reminder and one report, and each stop is a `stopped_without_report` event with the `action` taken.
A session in a turn whose log and terminal (`last_output/1`, tmux's `window_activity`) have been quiet for `config :joseph, :stall_after` gets a `task_stalled` report once in a turn.
A turn the harness says failed (Claude Code's `StopFailure` hook, the `turn_failed` signal) leaves the session idle and sends a `turn_failed` report upstream at once with the error, with no reminder and the same limit of one report for each message from someone else.
A notification that says the agent waits at a prompt in its terminal (`Joseph.Harness.waiting_at/2`), or a prompt its screen shows on two checks in a row (`Joseph.Harness.screen_waiting/1`, for a harness or a prompt with no such notification), with no permission request open, sends a `task_blocked` report with the end of the screen (`screen_tail/1`), once in a turn for each kind.
A call to a connector that was not made as the user allowed it is an `unapproved_call` event and a report of the same name (`Joseph.Tasks.SentCheck`, in [harnesses.md](harnesses.md)). It leaves the task's status and `attention` as they are.
The others set the session's `attention`, which any change of status clears, and which `list_tasks`, `get_task` (with `last_activity_at`) and the web UI show.
A worker whose turn ends with no report while it waits for a peer's reply is marked `attention: awaiting_peer` instead of being reminded ([messages.md](messages.md)); `Joseph.Sessions` leaves that mark out of the tasks that need looking at, and the page shows no warning for it.
Tests turn both off in `config/test.exs` (`:unreported_stop_grace` and `:stall_after`) and switch them on where they test them.

### A task that waits for something other than a person

`report_waiting` calls `Joseph.Tasks.declare_wait/4`, which checks the reason and the minutes and has the session's process write a `wait_declared` event (`reason`, `until`); it is refused with `:question_open` while a question of the task's own is open, and with `:stopped` for a task at rest that has `wait_for` or whose `attention` is neither `waiting` nor `awaiting_peer`, so that a job in the background cannot put a wait over a failure or a stop.
There is no column for it: the task has a wait when the latest of `wait_declared`, `wait_over`, `input_requested`, `turn_failed` and a `status_changed` to `running`, since the last input from anyone but the server, is a `wait_declared` (`declared_wait/1` in `Joseph.Sessions.Server`).
So a wait covers the rest after the turn it was declared in, and the next turn ends it, whoever starts it.
The way back from `waiting_input` to `running` does not count, because the same turn goes on after a permission request.
At the end of a turn, and when the process starts again, `rest/2` looks at the wait before `awaiting_peer`, since it has an end the worker set.
One whose time is ahead sets `attention: waiting` and writes `wait_started`, which has the pages read the task again and is where the time it has waited is counted from.
One whose time passed during the turn has the task look again at once.
A worker already at rest with one of those marks can renew its wait, which takes effect at once.
`message_unconfirmed` and `message_waiting` are never replaced by it.
`Joseph.Tasks.check_waits/1` runs each minute from `Joseph.Messages.check/1` and takes the time as an argument, for tests.
It asks the process of each idle worker that has declared a wait, and is marked `waiting`, `awaiting_peer` or not at all, to look (`Joseph.Sessions.check_wait/2`): a wait whose time has passed gets `wait_over` and the server's message `Server.wait_over_message/0`, and one in force that lost its mark gets it back.
The same look adds up the time the task has been at rest with a wait since the last `still_waiting` event, and at 24 hours writes another and sends the session upstream a `task_still_waiting` report (`Joseph.Tasks.report_still_waiting/3`), so a wait that is renewed again and again is reported once a day.
A `wait_declared` also allows a new reminder and a new `stopped_without_report` report, as a message does, so a task that waits, wakes and stops in silence is reported each time.
`Joseph.Sessions.waits/1` reads what a page's tasks wait for in one query, for the card, the task's page and `list_tasks`.
The tests are `test/joseph/task_wait_test.exs` and `test/joseph_web/live/task_wait_test.exs`.

### A turn stopped by a usage limit: `Joseph.Tasks.Resets`

A worker's `turn_failed` whose error is a limit (`Joseph.Usage.limit_error?/1`: `rate_limit`, `rate_limited`, `usage_limit_exceeded`) makes the task wait: the event's `action` is `waiting`, the row gets `wait_for` (the harness) and no `attention`, and no report goes upstream yet.
`wait_until` is set by a `limit_wait` event, from the error's text when it names its time zone (`Joseph.Tasks.Resets.from_text/2`, basis `error`), else from the usage figures (`Joseph.Usage.full_until/3`, basis `usage`), else `:unknown_pause` from now (basis `assumed`); `:margin` is added to a reset time.
The `turn_failed` report goes upstream when the time is first set, with `waits_for`, `resumes_at` and `basis`, under the key of the `turn_failed` event, so it is sent once.
It goes again, with `moved: true` and under the key of the `limit_wait` event, when the time is more than an hour from the one last reported (the latest `limit_wait` event with `told: true`), so small moves add up.
`Joseph.Tasks.Resets.run/1` makes one pass from the database: it sets the times that are not known, moves a due task whose window is still used up (`action: moved`), and otherwise lets one task of each harness go, by priority and then age, unless the harness is busy (`Joseph.Tasks.Resets.busy?/2`).
A harness is busy while a task of it that a pass let go has not come to rest: the row gets `wait_released_at` when the task is let go and loses it when the task is next `idle` or closed.
So a queued task that has not started, a message to carry on that could not be typed yet and a pause for a question all count, which is the one rule for "one at a time".
A task marked `stalled` or `blocked`, or let go longer ago than `:hold` (an hour), no longer counts, so one that hangs does not hold the others for good.
A task that was let go and fails on the limit again calls `Joseph.Tasks.Resets.put_off/4` before it goes idle, while it still counts as busy.
That moves the harness's other waiting tasks to the reset its error names, or by `:unknown_pause`, so a wrong time costs one task its try and not all of them.
Tasks of another model are left alone only when the error's text names the stopped task's model (a word of the model's name that is not in the harness's, such as "opus"): a limit that names no model is taken as shared by all of them. The wording of a single model's limit has not been seen, so this is a guess.
Every change to a session is made in its own process through `Joseph.Sessions.limit_wait/2`, which answers `{:error, :not_waiting}` for a session that no longer waits, so a task is never let go twice.
A pass ends a wait with `{:resume, seen, now}` and moves one with `{:until, at, basis, seen}`, where `seen` is the `wait_until` it read, and gets `{:error, :wait_moved}` when the row has another by then, so it never ends or moves a wait that began or moved after it looked.
`now` is the time of the pass: a session that answers late, after the pass went on and let another task go, finds the harness busy and answers `{:error, :busy}`.
A session that does not answer is logged and passed over, and what goes wrong for one harness leaves the others their pass.
An idle task that is let go gets one input from the server (`limit_resume:<status seq>` as its idempotency key), written in the transaction that ends the wait, so a failure cannot leave it with neither.
A message from anyone else that arrives before the agent was given that input cancels it (`reason: superseded`) and goes in its place.
When that input is cancelled or dropped while the task is idle and no other input is queued, the row loses `wait_released_at`, so the task no longer holds the others.
A queued task, made by `start_task` with `after_reset` (`Joseph.Tasks.Resets.start_after/3`, which counts only waiting tasks whose model shares the limit), is left to `Joseph.Tasks.Dispatcher`, which starts no task that has `wait_for` and does not let one hold its workspace against a later task.
A second limit failure after the task was carried on is reported with `retried: true` and waits no more, and later ones are `noted`.
Any change of status clears the wait, an input from anyone but the server ends an idle task's, and `{:cancel, meta}` (`cancel_task` with `only_wait`, the page's `#cancel-reset-wait`) ends it with `attention: turn_failed` for an idle task, unless it has `message_unconfirmed`, and a start for a queued one.
A wait called off before its time was known has told nobody of the failed turn, so its `turn_failed` report goes then, with `wait_cancelled: true`.
The settings are `config :joseph, :limit_resume` (`margin`, `unknown_pause`, `hold`, `tick`, in milliseconds); tests set `tick: nil`, which leaves the process out of `Joseph.Application.timed/0`, and call `run/1` with a time of their choosing (`test/joseph/tasks/resets_test.exs`).
The new fields of these events are not in `Joseph.History.Masks.project/1`, so agents reading the history see only the events' types.

### Closed sessions, cancels and stops

A session that has closed takes from its harness's signals only the end of a turn, which stops its agent and, for a task that completed, failed or was cancelled in the middle of a turn (not one archived, and never Joseph's), records the model and effort it ran with from the first such signal only (`final_turn` in the server's state, set when it closes from `starting`, `running` or `waiting_input`), since a task done in one turn completes inside it; the transcript is the one the harness finds by the session's own ID, never a path a hook names.
It takes no native ID, which picks the transcript `read_task_log` shows, no notification and no status, since anyone holding its token can still send them (`closed_signal/3` in the session server).
Closing a session settles its progress reminders: one typed in counts as delivered, one still queued is cancelled.
A cancel expires the session's permission requests and stops its agent before it closes the session, and is refused (`{:error, {:harness_not_stopped, reason}}`, with a `harness_stop_failed` event) when the harness cannot say the agent has gone; any other stop that fails is logged, and recorded with that event except in a conversation of Joseph's that has ended.
Neither the model and effort check nor `Joseph.Sessions.backfill_in_use/0` writes to such a conversation.

## Tasks and progress notes: `Joseph.Tasks`

`Joseph.Tasks`: the task and worker-reporting operations.
`delegate/2` (the `start_task` tool) goes through the policy.
`report_progress/4` writes a `progress` event, and the web app shows the latest note of an open task on its card and at the top of its page (`Joseph.Sessions.latest_progress/1`, the `progress_note` component).
At the default level a routine note goes no further, and one marked `important: true` also goes upstream at once as a `task_progress` report.
How much goes upstream follows the progress level, `off`, `important` (default) or `all`: the session's own `progress` from `start_task`, else the user's setting (`Joseph.Preferences.progress/0`).
Under `all` the session server sends routine notes as `task_progress_batch`, at most once in `:progress_batch_every`.
A worker `running` with no `attention` and no note for `:progress_reminder_after` gets one reminder typed in during the turn (`progress_reminded`; never counted as unread input, and cancelled if still queued at the end of the turn), and a spell that began with a reminder and lasts `:no_progress_report_after` is reported as `task_no_progress` (`no_progress`), at most once in `:no_progress_report_every` (`test/joseph/progress_watch_test.exs` tests the reminder and the report, and that a quiet spell gets one of `task_no_progress` and `task_stalled`, never both).
Neither runs for a session that has shown no sign of life within `stall_after`, which is the stall check's.
The card and the page show "No progress note for N min" (`no_note_line`, the `NoteAge` hook).
Tests turn the reminder off in `config/test.exs`.

## A task's start and elapsed time

A task's start and elapsed time: a session row holds `started_at` (when it left `queued` for `starting`) and `ended_at` (when it became `completed`, `failed` or `cancelled`), written once by `change_status!` in `Joseph.Sessions.Server` with the event; the migration filled them for older sessions from their `status_changed` events.
`Joseph.Sessions.Session.duration/2` is time on the clock from the start to the end, with waiting and idle time counted, and `nil` for a session that never started.
The `elapsed` component renders the instants in `data-from` and `data-to` and the `Elapsed` hook counts on in the browser with nothing sent by the server; `duration_label/1` and `duration` in `assets/js/hooks.js` write the same words, so change them together.
The task card shows the elapsed time and the start, the session page (`#session-times`) writes out the start, the end, the total and a wait in the queue of more than five seconds, and `get_task` and `list_tasks` with `full` give `started_at`, `ended_at` and `duration_seconds`.
