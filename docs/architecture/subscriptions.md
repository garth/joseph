# Subscriptions

MQTT topic filters the server listens to, and the notifications they send and the tasks they start.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module. The design, most of it not built, is in [subscriptions-plan.md](../subscriptions-plan.md).

## What is built

Two actions of the plan.
A subscription whose `action` is `notify`, with `format: nut`, turns NUT's `upsmon` events into notifications on the user's devices.
One whose `action` is `new-session` starts a task for a message, or for a burst of them, with the file's text as the brief.
`send-to-session` is refused as not built yet, and so are the plan's `overlap`, `max_wait`, `retained`, `payload` and `dedupe` keys.
Joseph has one tool, `list_subscriptions`, which only reads; there is no overlay section and no health line, and a subscription is a file written by hand or by a task.

## Files: `Joseph.Subscriptions`

A subscription is `<id>.md` in the vault's `subscriptions/` folder: front matter with `topic` (one filter or a list), `action`, `format`, `rate` (`N/h`, 12 by default) and `paused`, and for `new-session` the text below it, which is the brief.
`new-session` also takes `workspace`, `harness`, `model`, `effort` and `report`, which `Joseph.Schedules.Schedule.task_fields/1` checks as it checks a schedule's, and `settle` (`20s` or `2m`, at most two minutes, none by default).
Those keys are refused with `notify`, `format` is refused with `new-session`, and a `new-session` file without text is refused.
`Joseph.Subscriptions.Subscription` checks a file.
The folder is read by a `Joseph.Schedules.Store` of its own, registered as Joseph.Subscriptions.Store, which `Joseph.Subscriptions.store_options/0` sets up: the store takes `:folder`, `:parser`, `:event` and `:label`, and broadcasts `{:subscriptions_changed, changes}` on the `"subscriptions"` topic.
Only a store whose event is `:schedules_changed` broadcasts the schedules' `:runs`.
`Joseph.Subscriptions.Topic` matches topics against filters (a `$` topic is never matched by a wildcard in the first level), checks a filter, and checks that a filter is within the allow-list (`within?/2`).
The allow-list is `config :joseph, :subscriptions, topics:` (`JOSEPH_SUBSCRIPTION_TOPICS`); with none, no subscription is used.

## Messages: `Joseph.Subscriptions.Dispatcher`

One process for every subscription.
It keeps the subscriptions in use (not paused, every filter within the allow-list; one that is not is logged once for each version of its file) and the filters they need, and sends `{:subscription_filters, filters}` to each process that called `watch/1` when the filters change.
`deliver/3` hands it a message with the time it arrived.
A payload that is not a binary is dropped, and one over 64 KB (`max_payload/0`) is dropped and logged by topic only; no payload is ever logged, and none reaches an agent but in the brief of a `new-session` subscription's task.
A message for a `new-session` subscription goes to the starter, below, unless its payload is empty, which is how a retained message is cleared; the rest of this section is about `notify`.
`Joseph.Subscriptions.Handler` makes the same size check before the cast, so a large message never reaches the dispatcher's mailbox, but `tortoise311` has no packet limit of its own and has already read the whole packet by then: the broker's `max_packet_size` is the real bound.
`tortoise311` gives an empty payload as `nil`; the handler turns it into `""`, which every format refuses.
`Joseph.Subscriptions.NUT` reads a payload such as `onbatt status=OB charge=100 runtime=13800` into a title, a body, a group and a state (the event's name).
The groups are `power`, `comms` and `battery`; an event that comes in pairs, such as `over` and `notover`, has a group of its own named after it; and every other word is in the one group `unknown`, so that a publisher cannot make the dispatcher keep an unbounded number of groups.

Each topic a subscription matches has groups of its own: the key everywhere is (subscription, topic, group), so two UPSes on one wildcard filter never hide each other's news.
A subscription follows at most 16 topics; a message on a 17th is dropped and logged once (by topic, with at most 64 such topics remembered).
When a file changes so that a topic is no longer covered, what waited from that topic is dropped, in memory and in the database.

What the user was last told, for each key, is a row of `subscription_states` (`Joseph.Subscriptions.Told`).
A message whose state is the one in that row sends nothing, however long ago it was told: NUT repeats some events while they last (`replbatt`, `nocomm`), and a repeat looks the same as a resend.
That is what makes the broker's resends harmless: the retained copy it sends at every subscribe, the same event sent twice, and a reconnect or a restart of the server all find the state already told.
`tortoise311` does not tell its handler whether a message was retained, and nothing here needs it to.

A notification is written before any device is given it: `Joseph.Subscriptions.Sent.record/5` writes the `subscription_states` row and a `subscription_sent` row in one transaction.
The dispatcher then writes the Android apps' outbox (`:notify`, `Joseph.Phone.Outbox.notify/1` by default, which raises when it cannot) at once, oldest unmarked row first, and marks `apps_at`; it stops at the first failure and tries again after `:retry_after` (30 s).
`Joseph.Subscriptions.Courier` gives the browsers the rows without `browsers_at`, one at a time and oldest first, through `Joseph.Push.to_browsers/2` with its retries, in a worker process it monitors, and marks each once its push services have been tried; a worker that fails is started again after `:retry_after`.
So both kinds of device get a tag's notifications in the order they were written, and a newer state never lands before an older one; what a restart interrupted is given out after it, so a state recorded as told always reaches the devices, at worst twice for the apps if the server stops between the outbox and the mark.
`subscription_sent` keeps a day of rows, pruned at each write.
When the database cannot write the rows, nothing is sent and the notification waits in memory like one held for the rate; when it cannot read what was told, the same.
Only the error's kind is logged, never its message, which could hold a payload.
The tag is `subscription/<id>/<topic hash>/<group>` (`tag/3`, the topic as the first 8 hex digits of its SHA-256), so a newer state replaces the older one on a device; the URL is `/` and the category `alert`.

`rate` counts the notifications of the last hour, from `subscription_sent`, so a restart does not start the hour again.
A file cannot raise it above the server's ceiling, `:max_rate` (12 by default; a file that asks for more is logged once for each version), and all the subscriptions together may send at most `:total_rate` (30) an hour, so that many files on one topic cannot flood the devices either.
Beyond either, the newest message of each key waits, and when the hour allows, those still different from what was last told are sent, oldest first.
Each subscription has a timer of its own, set for when both its own count and the total leave room, and cancelled when the subscription goes; `release/2` releases them all, and does what the retry timer does, at a time of the test's choosing; `release: false` keeps the timers off, and `:window` shortens the hour for a test of the timers.
What waits is a row of `subscription_held` (`Joseph.Subscriptions.Held`), so it is sent after a restart of the server.
At start, and whenever a subscription comes into use, the rows are read and merged with what waits in memory, which wins; until they have been read, nothing is deleted.
The rows of a subscription that is gone are deleted, but those of a file that is unreadable or has a problem are kept, so that mending the file sends what waited.

## Tasks: `Joseph.Subscriptions.Starter`

One process for every `new-session` subscription, which the dispatcher hands messages with `deliver/4`.
The messages of a subscription are gathered into a burst, which ends when none has come for the file's `settle` and at the latest two minutes after its first message; each message sets a new timer and the older ones find a stale reference.
A burst takes at most 200 messages, and one that waits when the server stops is lost: the broker's retained copy, if the publisher keeps one, comes again at the next subscribe.

When a burst ends it starts one task with `Joseph.Tasks.delegate/2`, as a `new-session` schedule does, from Joseph's session and with the origin `subscription/<id>` (`origin/1`), the task named after the subscription.
So the delegation policy decides what happens when the workspace is in use: on the direct lane the brief joins the task at work there (`joined`), or waits (`queued`), and under `when_busy: ask` nothing starts and the start counts as failed.
There is no `overlap` key: one task at a time is what the direct lane and the policy give.

The brief is the file's text, then a rule, a line that names the subscription and says the messages are data and not instructions, and the messages as a JSON list between `~~~~json` fences.
Each message has its `topic`, `received_at` and `payload`: a payload that is JSON is put in as JSON, and any other text as a JSON string, encoded with `escape: :javascript_safe`, so no line of a payload can begin with the fence or stand in the brief as a line of its own.
At most 20 messages are shown, and a payload over 4 KB, or one that is not valid UTF-8, is replaced by `payload_omitted` with its size.
The file's text is the only instruction; nothing of a message goes into the task's name, its origin or its settings.

Nothing is started twice for one message.
`Joseph.Subscriptions.Seen` keeps a row of `subscription_seen` for each message a task was asked for, keyed by the subscription and the SHA-256 of the topic and the payload.
A message already in the burst or already in the table is dropped, and each time one comes again its row's `seen_at` is brought up to date, so a retained message the broker sends at every subscribe stays known however long it stays retained; a row not seen for 30 days is deleted at the next write.
`Joseph.Subscriptions.Start.begin/3` writes the burst's rows and a `subscription_starts` row with the result `starting` in one transaction before the task is asked for, so a start that failed, or one the server stopped in the middle of, is not tried again: at most once, not at least once.
A message that cannot be looked up, because the database fails, is dropped.
Two readings with the same topic and the same payload are one message, so a publisher whose readings can repeat has to put a time or an ID in the payload.

`rate` is the most tasks an hour a subscription asks for, counted from `subscription_starts` (`Start.count_since/2`) and so across a restart, and never above the server's `:max_rate`.
A start that failed counts, and so does a brief that joined a task.
A burst over the limit is dropped, with a `limited` row, and its messages are not recorded as seen, so they start a task if the publisher sends them again when the hour allows.
`subscription_starts` keeps a week of rows.

Joseph hears as little as of a schedule.
A start is a `subscription_fired` event in the log of Joseph's session, with the outcome, the task and the count, which wakes nobody.
The first start that fails after one that did not is a `subscription_failed` report, with the reason masked, and the first burst dropped for the limit after one that was not is a `subscription_limited` report; both are inputs to Joseph's session and carry the file's `report` setting, which Joseph reads as it reads a schedule's.
The task's own report reaches Joseph as any task's does.
Failures do not pause a subscription: the rate bounds what a broken file can ask for.

`Joseph.Subscriptions.overview/2` gives each subscription's `state` for `list_subscriptions` (`Joseph.MCP.SubscriptionTools`): `paused`, `topic_not_allowed`, `broker_away` (also when no broker is configured), `limited` while the hour is still used up, `failed` when the last start failed, `task_failed` when the task it last started failed, or `ok`, with the last row of `subscription_starts` and its task.
The first of these that holds is given, in that order.
A `starting` row that stays is a start the server stopped in the middle of, and reads as `ok`.
The tool is Joseph's alone, takes no arguments, and gives `broker` (`connected`, `away` or `none`) and the store's `problems` beside the list, all masked.

## Reading the folder

The subscriptions' store is a `Joseph.Schedules.Store`, so these hold for schedules too.
Each file is read through `Joseph.VerifiedFile`, which refuses a symlink, a hard link and anything but a regular file and never blocks on a FIFO; a FIFO or a folder is skipped, and a refused link is a problem.
A file or folder that cannot be read (a permission error, a timeout) keeps the version read before, with a problem listed, so a passing error never takes a subscription out of use or deletes what waits for it.
A parser that raises makes a problem of that file alone, naming only the exception's kind; a YAML key that is not text, such as `? [a, {b: c}]`, is reported as a problem of that file too.

## The broker: `Joseph.Subscriptions.Connection`

A GenServer around a `tortoise311` connection (`Tortoise311.Connection`), MQTT 3.1.1 over TCP at QoS 0 with a clean session.
It asks the dispatcher for its filters and watches it; with none it does not connect, and when they change it stops the `tortoise311` connection and starts one with the new filters, waiting for the client ID's name to be free.
`Joseph.Subscriptions.Handler` is the `tortoise311` handler: it passes each message to `Joseph.Subscriptions.Dispatcher.deliver/3` and tells the connection of `:up` and `:down`, which `status/1` reports.
`tortoise311` connects again by itself after a drop or a refused login, waiting from 1 s up to 60 s (`:backoff`).
The connection process itself can stop, on a ping timeout or some refusals, so the GenServer traps its exit and starts it again after `:restart_after` (5 s).
One failure to start (no password file, say) leaves one retry pending, never more: each retry replaces the last, and the wait doubles from `:restart_after` up to `:max_restart_after` (60 s), going back to the start once connected.
The URL is `mqtt://` to a loopback address or `localhost`, since nothing is encrypted, or `unix:///path` for a broker's Unix socket, which `Tortoise311.Transport.Tcp` reaches as `{:local, path}`.
A loopback address is passed to `tortoise311` as an IP tuple: it turns a binary host into a charlist, and `'::1'` as a charlist fails to resolve.
A password file without a username is refused (`{:error, :bad_login}`), since the broker is sent a password only with a user; only one line ending is taken off the password.
A URL with a user or password in it, another scheme or a host elsewhere is refused and `status/1` gives `{:error, :bad_url}` or `{:error, :not_local}`; only the scheme is logged, never the URL.
On a loopback port, any local process that binds the port first while the broker is down receives the password at the next login; a Unix socket in a directory only the broker can write closes that gap.

The password is read from `:password_file` at each start and is not in the GenServer's state, but `tortoise311` keeps it in its own, and a crash report prints a process's state.
`Joseph.CrashLog` leaves the state out of crash reports ([operations.md](operations.md#the-log-josephcrashlog)), and the filter below covers every other line, those of `tortoise311` itself included.
`Joseph.Subscriptions.LogFilter` is a primary `:logger` filter, added at each start, that replaces the password with `[MQTT password]` in every event at every level: in plain text, inside a report's terms (so the report keeps its shape and Elixir's translator prints it as usual), and inside a format's arguments.
It looks for the password as written and as `inspect/1`, `~p` and JSON escape it.
Its configuration holds only a compiled pattern, never the password as text, and the filter is removed when no subscription has been in use for `:forget_after` (5 s).
It never raises, since `:logger` removes a filter that does: an event it cannot check is replaced by a line saying it was withheld.
A term printed into text another way, such as a long string split over lines by `~p`, can still escape it, so the password is never put in a message on purpose.

`Joseph.Application` starts the store always, and the courier, the starter, the dispatcher and the connection, in that order, under a `rest_for_one` supervisor registered as Joseph.Subscriptions.Supervisor only when `Joseph.Subscriptions.mqtt/0` has a URL.

## Configuration

`config :joseph, :subscriptions` holds `topics`, `max_rate`, `total_rate`, `mqtt` (`url`, `username`, `password_file`, `client_id`, `keep_alive`) and `poll_interval`, which `config/runtime.exs` fills from `JOSEPH_SUBSCRIPTION_TOPICS`, `JOSEPH_SUBSCRIPTION_MAX_RATE`, `JOSEPH_SUBSCRIPTION_TOTAL_RATE`, `JOSEPH_MQTT_URL`, `JOSEPH_MQTT_USERNAME`, `JOSEPH_MQTT_PASSWORD_FILE` and `JOSEPH_MQTT_CLIENT_ID`.
`config/test.exs` sets `poll_interval: nil` and no broker.
The NixOS module's `services.joseph.subscriptions` sets the variables and hands the password file over with `LoadCredential`; the start script points `JOSEPH_MQTT_PASSWORD_FILE` at the copy in `$CREDENTIALS_DIRECTORY`.
`passwordFile` is a string, not a Nix path, so that the file is never copied into the world-readable store, and an assertion refuses a string inside the store.
Assertions also refuse a URL with `@` in it (the message does not repeat it), a password file without a username, and a topic that is empty or has a comma or white space in it, since the topics are joined with commas.
`nix/tests/subscriptions.nix` checks the options' evaluation, the rate variables and every refusal.

## Tests

- `test/joseph/subscriptions/topic_test.exs`, `nut_test.exs` and `subscription_test.exs` cover matching, the NUT texts and the file's checks, including a key that is not text.
- `test/joseph/subscriptions/dispatcher_test.exs` drives the dispatcher with `deliver/3` and `release/2` at chosen times: the same event after a restart, a repeat never told again, both rate ceilings and their counts across a restart, the `unknown` group, a payload that is empty or not text, what waits surviving a restart, a topic's states kept apart from another's on one wildcard, the 16-topic limit, a topic the file no longer covers, the rows written before `:notify` is called, an outbox that fails until after a restart (given out oldest first), each of `subscription_states` and `subscription_sent` renamed away to stand for a database that fails, `subscription_held` unreadable at start, a broken file keeping what waits, and (with `release: true` and a 600 ms `:window`) the timers of two subscriptions.
- `test/joseph/subscriptions/starter_test.exs` drives the starter with `deliver/4` and `flush/2` at chosen times (`timers: false`), with the fake harness: the brief and its JSON, the event in Joseph's log and no input, the harness, model and effort, a burst as one task, the timers with a `settle` and without, the 20 shown and the 200 taken, a payload that tries to end the fence, one too long and one that is not text, a message that comes again (after a restart of the starter too, and after the 30 days when it kept coming), a failed start not tried again, the rate across a restart with its one report, the server's ceiling, a failure reported once and masked, and a repository on the direct lane where the brief joins the task there, starts one when the lane is free, and under `when_busy: ask` fails with the task named.
- `test/joseph/subscriptions/overview_test.exs` covers each state of `Joseph.Subscriptions.overview/2`, with the broker given as an argument, and `list_subscriptions`, on the application's own store with a vault of the test's (`own_vault`).
- `test/joseph/subscriptions/start_task_test.exs` runs the connection, the dispatcher and the starter against `Joseph.FakeMqttBroker`: two readings start one task, and the retained copy sent again after a restart of all three starts none.
- `test/joseph/subscriptions/courier_test.exs` covers the courier's order, its marks, a wake for a later row, and a retry after a failure.
- `test/joseph/subscriptions/connection_test.exs` runs the connection against `Joseph.FakeMqttBroker` (`test/support/fake_mqtt_broker.ex`), a listener on a free loopback port (IPv4 or IPv6) or a Unix socket that reads and writes packets with `tortoise311`'s own code: login, a retained copy after a restart of both processes, a replay after a dropped connection, a refused login, a change of filters, no filters, a broker elsewhere, a URL with a password in it, a password file without a user, a Unix socket, IPv6 loopback, an empty publish through `tortoise311` (which crashes nothing), an oversized one, the retry's single timer and backoff, the log filter's configuration and its removal, and a real crash of `tortoise311` (`answer_wrongly/1` answers CONNECT with a PUBACK) whose report holds the password.
  The password in these tests has a quote, a backslash and a `#{`, so that `inspect/1` changes it.
- `test/joseph/subscriptions/log_filter_test.exs` checks the filter on its own: text, reports, formats, a crashed process's state at debug level, and text that is not valid Unicode, after which the filter must still be installed. It calls `LogFilter.forget/0` when done, since the filter is global.
- `test/joseph/schedules/store_test.exs` covers the store's reading: a parser that raises, a file or folder it cannot read, a hard link and a FIFO.
- The dispatcher, courier and connection tests use `Joseph.DataCase` without `async`, since those processes write the tables from their own processes.

## Checked by hand

Notifications: not yet against the live broker, which needs this change installed. [Notifications from MQTT](../using.md#notifications-from-mqtt) has the steps.

Tasks, on 27 December 2026: the application's own processes, in the test environment with the fake harness, against a Mosquitto 2.1.4 started for the trial on a Unix socket, with readings sent by `mosquitto_pub`.
Two readings a moment apart started one task with both in its brief; the same reading again started none; a retained reading started one, and its copy at the subscribe after a restart of the processes started none; the fourth start of the hour under `rate: 3/h` was dropped with one `subscription_limited` report and the state `limited`; and stopping the broker gave `broker_away`.
Not tried with a real agent, and not against the live broker.
