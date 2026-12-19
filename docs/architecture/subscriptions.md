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
`Joseph.Subscriptions.NUT` reads a payload such as `onbatt status=OB charge=100 runtime=13800` into a title, a body, a group (`power`, `comms` or `battery`; an unknown event is a group of its own) and a state (the event's name).

What the user was last told, for each subscription and group, is a row of `subscription_states` (`Joseph.Subscriptions.Told`).
A message whose state is the one in that row, told less than a week ago, sends nothing.
That is what makes the broker's resends harmless: the retained copy it sends at every subscribe, the same event sent twice, and a reconnect or a restart of the server all find the state already told.
`tortoise311` does not tell its handler whether a message was retained, and nothing here needs it to.
A state that lasts, such as `replbatt`, is told again after a week, since NUT sends no event when the battery is replaced.
The row is stored before the notification is sent, so a crash in between loses a notification and never sends one twice; a test that receives the notification can stop the dispatcher at once.

`rate` counts the notifications of the last hour in memory.
Beyond it the newest message of each group waits, and when the hour allows, those still different from what was last told are sent, oldest group first; `release/2` does it with a time of the test's choosing, and `release: false` keeps the timer off.
A notification goes to `Joseph.Push.notify/2` in a task of its own, with `url: "/"`, the tag `subscription/<id>/<group>` (so a newer state replaces the older one on a device) and the category `alert` (`Joseph.Phone.Outbox`).

## The broker: `Joseph.Subscriptions.Connection`

A GenServer around a `tortoise311` connection (`Tortoise311.Connection`), MQTT 3.1.1 over TCP at QoS 0 with a clean session.
It asks the dispatcher for its filters and watches it; with none it does not connect, and when they change it stops the `tortoise311` connection and starts one with the new filters, waiting for the client ID's name to be free.
`Joseph.Subscriptions.Handler` is the `tortoise311` handler: it passes each message to `Joseph.Subscriptions.Dispatcher.deliver/3` and tells the connection of `:up` and `:down`, which `status/1` reports.
`tortoise311` connects again by itself after a drop or a refused login, waiting from 1 s up to 60 s (`:backoff`).
The connection process itself can stop, on a ping timeout or some refusals, so the GenServer traps its exit and starts it again after `:restart_after` (5 s).
The URL must be `mqtt://` to a loopback address or `localhost`, since nothing is encrypted; anything else is logged and `status/1` gives `{:error, :not_local}` or `{:error, :bad_url}`.

The password is read from `:password_file` at each start and is not in the GenServer's state, but `tortoise311` keeps it in its own, and a crash report prints a process's state.
`Joseph.Subscriptions.LogFilter` is a primary `:logger` filter, added at each start, that replaces the password with `[MQTT password]` in every error-level event and every plain message.
The tests check that a refused login and a dropped connection log nothing with the password in it.

`Joseph.Application` starts the store always, and the dispatcher and connection under a `rest_for_one` supervisor registered as Joseph.Subscriptions.Supervisor only when `Joseph.Subscriptions.mqtt/0` has a URL.

## Configuration

`config :joseph, :subscriptions` holds `topics`, `mqtt` (`url`, `username`, `password_file`, `client_id`, `keep_alive`) and `poll_interval`, which `config/runtime.exs` fills from `JOSEPH_SUBSCRIPTION_TOPICS`, `JOSEPH_MQTT_URL`, `JOSEPH_MQTT_USERNAME`, `JOSEPH_MQTT_PASSWORD_FILE` and `JOSEPH_MQTT_CLIENT_ID`.
`config/test.exs` sets `poll_interval: nil` and no broker.
The NixOS module's `services.joseph.subscriptions` sets the variables and hands the password file over with `LoadCredential`; the start script points `JOSEPH_MQTT_PASSWORD_FILE` at the copy in `$CREDENTIALS_DIRECTORY`.
`nix/tests/subscriptions.nix` checks the options' evaluation.

## Tests

- `test/joseph/subscriptions/topic_test.exs`, `nut_test.exs` and `subscription_test.exs` cover matching, the NUT texts and the file's checks.
- `test/joseph/subscriptions/dispatcher_test.exs` drives the dispatcher with `deliver/3` and `release/2` at chosen times, including the same event after a restart of the dispatcher, and the week's reminder.
- `test/joseph/subscriptions/connection_test.exs` runs the connection against `Joseph.FakeMqttBroker` (`test/support/fake_mqtt_broker.ex`), a listener on a free loopback port that reads and writes packets with `tortoise311`'s own code: login, a retained copy after a restart of both processes, a replay after a dropped connection, a refused login, a change of filters, no filters, a broker elsewhere, and the log filter.
- Both use `Joseph.DataCase` without `async`, since the dispatcher writes `subscription_states` from its own process.

## Checked by hand

Not yet against the live broker, which needs this change installed. [Notifications from MQTT](../using.md#notifications-from-mqtt) has the steps.
