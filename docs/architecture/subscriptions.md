# Subscriptions

MQTT topic filters the server listens to, and the notifications they send.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module. The design, most of it not built, is in [subscriptions-plan.md](../subscriptions-plan.md).

## What is built

The first slice of the plan: a subscription whose `action` is `notify`, with `format: nut`, which turns NUT's `upsmon` events into notifications on the user's devices.
The actions that start a task or send a message (`new-session`, `send-to-session`) are refused as not built yet, and so are the plan's `settle`, `max_wait`, `retained`, `payload` and `dedupe` keys.
There are no tools for Joseph, no overlay section and no health line: a subscription is a file written by hand or by a task.

## Files: `Joseph.Subscriptions`

A subscription is `<id>.md` in the vault's `subscriptions/` folder, front matter only: `topic` (one filter or a list), `action`, `format`, `rate` (`N/h`, 12 by default) and `paused`.
`Joseph.Subscriptions.Subscription` checks a file.
The folder is read by a `Joseph.Schedules.Store` of its own, registered as Joseph.Subscriptions.Store, which `Joseph.Subscriptions.store_options/0` sets up: the store takes `:folder`, `:parser`, `:event` and `:label`, and broadcasts `{:subscriptions_changed, changes}` on the `"subscriptions"` topic.
Only a store whose event is `:schedules_changed` broadcasts the schedules' `:runs`.
`Joseph.Subscriptions.Topic` matches topics against filters (a `$` topic is never matched by a wildcard in the first level), checks a filter, and checks that a filter is within the allow-list (`within?/2`).
The allow-list is `config :joseph, :subscriptions, topics:` (`JOSEPH_SUBSCRIPTION_TOPICS`); with none, no subscription is used.

## Messages: `Joseph.Subscriptions.Dispatcher`

One process for every subscription.
It keeps the subscriptions in use (not paused, every filter within the allow-list; one that is not is logged once for each version of its file) and the filters they need, and sends `{:subscription_filters, filters}` to each process that called `watch/1` when the filters change.
`deliver/3` hands it a message with the time it arrived.
A payload over 64 KB is dropped and logged by topic only; no payload is ever logged or reaches an agent.
`Joseph.Subscriptions.NUT` reads a payload such as `onbatt status=OB charge=100 runtime=13800` into a title, a body, a group, a state (the event's name) and whether the state lasts.
The groups are `power`, `comms` and `battery`; an event that comes in pairs, such as `over` and `notover`, has a group of its own named after it; and every other word is in the one group `unknown`, so that a publisher cannot make the dispatcher keep an unbounded number of groups.

What the user was last told, for each subscription and group, is a row of `subscription_states` (`Joseph.Subscriptions.Told`).
A message whose state is the one in that row sends nothing.
That is what makes the broker's resends harmless: the retained copy it sends at every subscribe, the same event sent twice, and a reconnect or a restart of the server all find the state already told.
`tortoise311` does not tell its handler whether a message was retained, and nothing here needs it to.
A state that lasts (`replbatt`, `commbad` and `nocomm`) is told again when it was told a week ago or more, since NUT sends no event when the battery is replaced.
No other state ever is: `online` replayed by the broker a month later tells nothing.
The row is stored before the notification is sent, so a crash in between loses a notification and never sends one twice; a test that receives the notification can stop the dispatcher at once.
When the database cannot read or write the row, the error's kind is logged (never its message) and the notification is sent all the same: one twice is better than none.

`rate` counts the notifications of the last hour in memory.
A file cannot raise it above the server's ceiling, `:max_rate` (12 by default; a file that asks for more is logged once for each version), and all the subscriptions together may send at most `:total_rate` (30) an hour, so that many files on one topic cannot flood the devices either.
Beyond either, the newest message of each group waits, and when the hour allows, those still different from what was last told are sent, oldest group first.
Each subscription has a timer of its own, set for when both its own count and the total leave room, and cancelled when the subscription goes; `release/2` releases them all at a time of the test's choosing, `release: false` keeps the timers off, and `:window` shortens the hour for a test of the timers.
What waits is a row of `subscription_held` (`Joseph.Subscriptions.Held`), written only when a group's waiting state changes, so it is sent after a restart of the server; the rows of a subscription no longer in use are deleted.
The hour's count is not stored: a restart lets the hour start again, which can send at most one more hour's worth, and storing every send would write to the database for each notification.
A notification goes to `Joseph.Push.notify/2` in a task of its own, with `url: "/"`, the tag `subscription/<id>/<group>` (so a newer state replaces the older one on a device) and the category `alert` (`Joseph.Phone.Outbox`).

## The broker: `Joseph.Subscriptions.Connection`

A GenServer around a `tortoise311` connection (`Tortoise311.Connection`), MQTT 3.1.1 over TCP at QoS 0 with a clean session.
It asks the dispatcher for its filters and watches it; with none it does not connect, and when they change it stops the `tortoise311` connection and starts one with the new filters, waiting for the client ID's name to be free.
`Joseph.Subscriptions.Handler` is the `tortoise311` handler: it passes each message to `Joseph.Subscriptions.Dispatcher.deliver/3` and tells the connection of `:up` and `:down`, which `status/1` reports.
`tortoise311` connects again by itself after a drop or a refused login, waiting from 1 s up to 60 s (`:backoff`).
The connection process itself can stop, on a ping timeout or some refusals, so the GenServer traps its exit and starts it again after `:restart_after` (5 s).
One failure to start (no password file, say) leaves one retry pending, never more: each retry replaces the last, and the wait doubles from `:restart_after` up to `:max_restart_after` (60 s), going back to the start once connected.
The URL is `mqtt://` to a loopback address or `localhost`, since nothing is encrypted, or `unix:///path` for a broker's Unix socket, which `Tortoise311.Transport.Tcp` reaches as `{:local, path}`.
A URL with a user or password in it, another scheme or a host elsewhere is refused and `status/1` gives `{:error, :bad_url}` or `{:error, :not_local}`; only the scheme is logged, never the URL.
On a loopback port, any local process that binds the port first while the broker is down receives the password at the next login; a Unix socket in a directory only the broker can write closes that gap.

The password is read from `:password_file` at each start and is not in the GenServer's state, but `tortoise311` keeps it in its own, and a crash report prints a process's state.
`Joseph.Subscriptions.LogFilter` is a primary `:logger` filter, added at each start, that replaces the password with `[MQTT password]` in every event at every level: in plain text, inside a report's terms (so the report keeps its shape and Elixir's translator prints it as usual), and inside a format's arguments.
It looks for the password as written and as `inspect/1`, `~p` and JSON escape it.
It never raises, since `:logger` removes a filter that does: an event it cannot check is replaced by a line saying it was withheld.
A term printed into text another way, such as a long string split over lines by `~p`, can still escape it, so the password is never put in a message on purpose.

`Joseph.Application` starts the store always, and the dispatcher and connection under a `rest_for_one` supervisor registered as Joseph.Subscriptions.Supervisor only when `Joseph.Subscriptions.mqtt/0` has a URL.

## Configuration

`config :joseph, :subscriptions` holds `topics`, `max_rate`, `total_rate`, `mqtt` (`url`, `username`, `password_file`, `client_id`, `keep_alive`) and `poll_interval`, which `config/runtime.exs` fills from `JOSEPH_SUBSCRIPTION_TOPICS`, `JOSEPH_SUBSCRIPTION_MAX_RATE`, `JOSEPH_SUBSCRIPTION_TOTAL_RATE`, `JOSEPH_MQTT_URL`, `JOSEPH_MQTT_USERNAME`, `JOSEPH_MQTT_PASSWORD_FILE` and `JOSEPH_MQTT_CLIENT_ID`.
`config/test.exs` sets `poll_interval: nil` and no broker.
The NixOS module's `services.joseph.subscriptions` sets the variables and hands the password file over with `LoadCredential`; the start script points `JOSEPH_MQTT_PASSWORD_FILE` at the copy in `$CREDENTIALS_DIRECTORY`.
`passwordFile` is a string, not a Nix path, so that the file is never copied into the world-readable store, and an assertion refuses a string inside the store.
`nix/tests/subscriptions.nix` checks the options' evaluation, the rate variables and both refusals.

## Tests

- `test/joseph/subscriptions/topic_test.exs`, `nut_test.exs` and `subscription_test.exs` cover matching, the NUT texts and the file's checks.
- `test/joseph/subscriptions/dispatcher_test.exs` drives the dispatcher with `deliver/3` and `release/2` at chosen times, including the same event after a restart of the dispatcher, the week's reminder for a lasting state and none for any other, both rate ceilings, the `unknown` group, what waits surviving a restart, and (with `release: true` and a 600 ms `:window`) the timers of two subscriptions.
- `test/joseph/subscriptions/connection_test.exs` runs the connection against `Joseph.FakeMqttBroker` (`test/support/fake_mqtt_broker.ex`), a listener on a free loopback port or a Unix socket that reads and writes packets with `tortoise311`'s own code: login, a retained copy after a restart of both processes, a replay after a dropped connection, a refused login, a change of filters, no filters, a broker elsewhere, a URL with a password in it, a Unix socket, the retry's single timer and backoff, and a real crash of `tortoise311` (`answer_wrongly/1` answers CONNECT with a PUBACK) whose report holds the password.
  The password in these tests has a quote, a backslash and a `#{`, so that `inspect/1` changes it.
- `test/joseph/subscriptions/log_filter_test.exs` checks the filter on its own: text, reports, formats, a crashed process's state at debug level, and text that is not valid Unicode, after which the filter must still be installed. It calls `LogFilter.forget/0` when done, since the filter is global.
- Both use `Joseph.DataCase` without `async`, since the dispatcher writes `subscription_states` from its own process.

## Checked by hand

Not yet against the live broker, which needs this change installed. [Notifications from MQTT](../using.md#notifications-from-mqtt) has the steps.
