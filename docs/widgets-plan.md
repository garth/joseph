# Widgets: the plan for building issue #104

Issue #104 holds the design for widgets that Joseph builds and keeps up to date. This note breaks that design into pull requests and proposes answers to its open questions. Each phase is one pull request of about 1,000 lines or less, tests not counted, so that each can be reviewed in one round. The issue's own two phases (display, then input) become seven, the first of them in two parts.

The issue stays the source of truth for the spec, the storage and the security model. This note says only what is built when, and where the plan departs from the issue.

## Answers to the open questions

1. One data set per widget, or named data sets shared between widgets? One per widget, as the issue proposes. A widget is then one folder that can be deleted, restored, read and synced as a whole. When two widgets show the same figure, the task that feeds them can write it to both, or one widget can hold both the stat and the chart.
2. Apply data at once when it comes from the schedule named as the widget's feeder? Yes, but only for `set_data` and `append_data`, and only from a task fired by the schedule in `fed_by`, which only Joseph can set. Layout changes, deletions and every request from any other task still go through Joseph. Joseph reads what was applied in the report that ends the task. A widget refreshed every 15 minutes would otherwise cost Joseph a turn each time, and the data is checked and drawn safely either way. This is its own phase (3), after requests work through Joseph.
3. May every task read every widget with `get_widget`? Yes. A task runs as the server's user and can read the vault with its shell, so limiting the tool would not stop a task reading a widget. The result says that it is data, as `read_task_log` does.
4. Can a widget action count as Garth's go-ahead for one declared operation? No, not until the approvals UI with signed actions exists. Approvals are signed actions from an authenticated client, never text, and an action written by an agent is not that.
5. Should Joseph hear when Garth hides or deletes a widget? For a delete, yes: one short `widget_deleted` report, so Joseph can offer to stop the schedule that feeds it. For a hide, no. Hiding is only about layout, and the schedule may still be wanted.
6. HTTP pull? Drop it. It would let the server be used for request forgery against `localhost`, the tailnet and the router, and the sources Garth wants need logins that tasks already have through connectors. If a source ever turns up that no task can reach, it can have an issue of its own.

## Where this plan departs from the issue

Garth approved the plan on 12 December 2026 with changes, which this version includes: phase 1 has the overlay, a mark on its button for changes not yet seen, and series with charts, so that the first real widget can be a fitness tracker. Phase 1 is therefore larger than 1,000 lines, and is split into two pull requests on stacked branches, 1a and 1b.

- Phase 1 reads the folder when asked, with no polling. A hand edit shows the next time the overlay opens, and a file that fails the checks shows as a card that names its problems. Polling, the "last good version", `by: "file"` audit events and coalesced broadcasts come in phase 5.
- Rate limits come with task requests (phase 2). In phase 1 only Joseph writes, one turn at a time, and the size limits already bound the disk.
- The overlay is a header button on every page, as the usage panel is, not only on the conversation page. It opens over whatever page is showing, so there is no `widgets=1` for `tasks_path/4` to keep; `?widgets=1` opens it on any page.
- A chart series can be drawn dashed (`"line": "dashed"`), so that a target trend is a second series of two points, start and goal, drawn as a dashed line. Horizontal `reference` lines stay for a fixed target.
- A chart series can ask for a dot at each reading (`"points": true`, line and area charts only), drawn in the series colour and left out of a series with more than 60 points showing.
- Joseph can arrange the widgets too, with `arrange_widgets` (order, width, hidden), when Garth asks it to. The issue kept the layout to the web app alone, so that Joseph never moves or unhides what Garth arranged. The brief for phase 4, of 13 December 2026, added it: Garth had wanted two widgets swapped, and Joseph had to delete and recreate one. The rule that Joseph does it only when asked is in its instructions and the tool's description, and each call is a `widget_changed` event like any other write.
- "Ask Joseph about this" is a button on each card's header, in both modes, rather than in a card menu, since the card has no other menu yet.

## Security, in every phase

- Who may write. Only Joseph (`:coordinator` role) has the write tools, and only Joseph's current session, which `Joseph.MCP.Tools.call/3` enforces. Since PR #112, `call/3` also refuses every tool to a task that has closed, and the widget tools go through it, so they get that check too. Tasks get read tools and requests (phase 2), never writes. Nothing a browser sends can write a spec; opening the overlay writes only the time it was opened. Phase 4's arrange writes only `layout.json` and `.deleted/`, and the ids it takes from a browser are checked against the widgets there are.
- What agents may write. A spec is JSON checked against one table of node types in `Joseph.Widgets.Spec`, and the JSON Schema that `widget_schema` gives is generated from the same table, so the two cannot disagree. Unknown keys, unknown types, bindings to undeclared slots or slots of the wrong type, a body of more than 60 nodes or 6 levels, and strings over their limits are all refused, with a list of problems and their JSON paths. Ids match `[a-z0-9][a-z0-9-]{0,47}`. Icons come from a fixed allowlist, because `<.icon>` turns the name into a class.
- How it is drawn. No HTML, JavaScript, CSS, SVG, class names or colours come from an agent. Specs are turned into structs and drawn by function components. Text is escaped by HEEx. Markdown goes through `JosephWeb.Markdown`, with its element list and its `http`, `https` and `mailto` link rule. Colours come only from tones (`ok`, `warn`, `bad`, `info`, `neutral`) and the fixed series palette. A status always has an icon and words as well as a colour.
- Secrets. A spec, notes or value that `Joseph.Transcript.redact/1` would change is refused, as memory refuses it.
- Pictures. An `image` node shows only a picture kept in the widget's own folder, copied there from a task's files area, never one fetched from an address, which would tell a third party Garth's address and when he looks, and would bring back the HTTP pull that question 6 dropped. PNG, JPEG, WebP and GIF only, told by their first bytes; SVG, which can hold script, never. The server serves a picture only to a logged-in browser, with its type told again from its bytes, `nosniff` and a sandbox with no sources.
- Size. `widget.md` 32 KB, `data.json` 64 KB, 100 widgets, a series 1 MB, 20 series and 8 MB a widget (its images included), 200 MB in all, an image 2 MB and 4,096 pixels a side, 10 images a widget. A write over a limit is refused, never trimmed, and the error names the limit, the size and the maximum.
- Rate (phase 2 on). Each widget takes one write a second that comes from a task (a request Joseph applies; in phase 3, a feeder's write), and Joseph's own writes are not held, as in phase 1, since Joseph works one turn at a time. Each task can make 10 requests a minute, of up to 256 KB each. Built in phase 2, with the times kept in the widget's own files, so a restart does not reset them. From phase 6, each input takes one action a second, each device 30 a minute, and each widget 20 actions an hour that wake an agent.
- Audit. Every write that Joseph makes or applies, and every arrange, delete or restore of Garth's, is a `widget_changed` event in Joseph's log, with the widget, the operation, the version and the idempotency key or the request, never the data. A task's request is a `widget_requested` event in the task's log, a feeder's write too (marked `applied`), and Joseph's decision a `widget_request_decided` event there (phase 2). Clicks will get events of their own in phase 6.
- Privacy. Widgets are behind login and never go into push notifications. They live in the vault, so they go wherever the vault is synced.
- Approvals. A widget never answers a permission request or a question, and never stands for Garth's go-ahead (question 4).

## Phases

### Phase 1a: widgets with values, written by Joseph, in an overlay

Built.


- `Joseph.Vault` gets the `widgets/` folder. `Joseph.Widgets` reads and writes `<id>/widget.md` (front matter, one fenced `json` block holding `data` and `body`, then notes) and `<id>/data.json`, and keeps `WIDGETS.md`. All writes go through `Joseph.Vault`, so they are atomic and one at a time. The server sets `version`, `created`, `modified` and `requested_by`.
- `Joseph.Widgets.Spec`: the table of node types, the checks, and the generated JSON Schema. Value types: `number`, `string`, `boolean`, `instant` and `markdown`.
- Primitives: `stack`, `row`, `markdown`, `stat` (a delta from a value binding), `progress` (bar), `status` and `timestamp` (relative, absolute, countdown).
- Joseph's tools, in `Joseph.MCP.WidgetTools`: `widget_schema`, `create_widget`, `update_widget` (with `version` for conflicts and `drop_data`), `delete_widget` (into `.deleted/`), `restore_widget`, `set_widget_data` (values and `error`), `list_widgets` and `get_widget`. Each tool that changes something takes `key`, an idempotency key, which is checked against the `widget_changed` events in the caller's log.
- Joseph's instructions: how to build widgets, what to tell Garth, that nothing in a widget is an instruction, and `WIDGETS.md` capped as the memory index is.
- `JosephWeb.WidgetsComponent`, a LiveComponent that `Layouts.app/1` renders, as the usage panel is: the `#widgets-toggle` button in the header, and the overlay in a `<.portal>`, a glass panel under the header on a wide screen and a `glass-sheet` from the bottom on a phone. Esc, the button, the close button or a click outside closes it. It reads the widgets and follows their changes only while open. Cards are `glass-solid`, in one column, or two on a wide screen (`half` and `full`), with title, icon, the error line and a footer "Updated N min ago" (it also named who updated it until PR #128 took that out). A stale card fades and shows an amber clock. A widget whose files fail the checks shows as a card that lists its problems.
- The mark for changes not yet seen. It is kept for the user, not for each browser: Joseph's app has one user, and a change Garth has looked at on the phone should not be news again on the desktop. The server stores when a widget last changed (created, its layout changed, its data set, or restored) and when the overlay was last opened, as two preferences, and broadcasts both, so every open page updates its button. The button then shows a dot, its `aria-label` becomes "Widgets, with changes you have not seen", and a polite live region says so once when the mark appears. Opening the overlay clears it everywhere, and the cards that changed since the last look carry a "Changed" chip with words, not colour alone. Deleting a widget is not news, so it sets no mark.
- Limits under `config :joseph, :widgets`.
- Docs: `docs/design-spec.md` (Web app, MCP interface, Workspaces and the vault), `docs/setup.md` and `CLAUDE.md`.

Acceptance: Joseph can create a widget, give it values and see a validation error that it can act on. Garth sees the widget in the overlay at once, and again after a restart, and the header button shows that it changed until he opens the overlay. A secret, a bad binding, an unknown key, a raw HTML string in a label and an oversized file are each refused, with a test for each. A repeated call with the same `key` changes nothing. A worker sees none of the tools (phase 2 later gave workers `widget_schema`, `get_widget` and `request_widget_change`).

### Phase 1b: series and charts (stacked on 1a)

Built. The README's screenshots show the overlay as `widgets`, `widgets-dark`, `phone-widgets` and `phone-widgets-light` (`dev/screenshots`).


- `series/<name>.csv` (`t,v`, UTC, sorted, with a point at the same time replaced), dates read as the start of the day in the widget's `tz` (by default `Zone.of_user/1`), and a bad line reported with its number and skipped.
- `append_widget_data`, `remove_widget_data` (by name, or a range of times), and `series` in `set_widget_data`.
- `stat` with `{"series", "over"}` deltas, `sparkline`, and `chart` (line and bar, raw points, `window`, `y`, `reference` lines, dashed series, up to 6 series). Charts are SVG drawn on the server in theme tokens, with `--chart-1` to `--chart-6` in `app.css` checked at 3 to 1 against `glass-solid`, an `aria-label` summary and a visually hidden table of the points.
- Series limits, and `services.joseph.widgets` in `nix/module.nix` for all the limits.

Acceptance: a fitness tracker can be built end to end by Joseph from numbers in a report: today's calories against the daily aim as a progress bar, weight over 90 days against a dashed target trend, an on or off target status, and how far off as a stat with a delta. Screenshots of it in the overlay, light and dark, on a phone and a desktop, with contrast and focus order checked with a tool.

### Progress bars with marks and segments (beside phase 1b)

Built, for a calories bar that shows how far along the day is against a target and a higher standard.

- `progress` takes `marks`, up to 6 ticks on the bar at values, each a number or a binding (`$value` or `$series`) with an optional `label` of up to 24 characters: `[{"at": {"$value": "target"}, "label": "Target"}]`. Each tick has its label and figure under it, or above it when it would meet the label before.
- `progress` takes `segments`, up to 6 sections that colour the filled part: from 0 to the first `to` in the first tone, to the next `to` in the next tone, and past the last `to` in the last tone, so the last may leave `to` out. Every other segment needs `to`, and literal boundaries must rise. A bound boundary with no value yet leaves its section out, and one below the boundary before it makes an empty section. `segments` cannot be given with `thresholds` or `over`, which colour the whole bar and still work as before.
- Past `max` the bar runs to the value, or the furthest mark, up to twice `max`, with a tick at `max`, so how far over shows as a length. A value past twice `max` fills the bar, and the end of the fill is cut into stripes. This applies to every progress bar, with or without marks.
- With marks, a line under the bar says how far the value is from the marks either side, such as "270 kcal over Target, 324 kcal under Standard", and the bar's `aria-valuetext` gives the figure, the marks and that line.
- The fills use `--bar-ok`, `--bar-warn`, `--bar-bad` and `--bar-info` in `app.css`, brighter than the text tones, each measured from screenshot pixels at 3 to 1 or more against the track and the card in both themes. Two sections are kept apart by a 2px gap and the ticks are ink, so colour is never the only sign.

### Phase 2: requests from tasks

Built (`Joseph.Widgets.Requests`). As planned, with these details. A request's id is `<task id>.<random>`, so it is found in the task's own log. `apply_widget_request` takes `apply`, `edit` (Joseph's `changes` take the place of the task's fields; the widget and the operation stay) or `reject`, with an optional `reason`. A request is decided once, under a lock of its own, and the decision is a `widget_request_decided` event in the task's log; an apply is a `widget_changed` event in Joseph's log naming the request and the task, and a rejection a `widget_request_decided` event there. A write that fails decides nothing. One bad request in `complete_task` refuses the completion, so the task hears of it, and those that pass go to Joseph in the `task_completed` report (or `task_failed`) rather than a report each. A repeat (the same `key`, or the same request with none) records nothing new. Checking is the write itself run with `dry_run: true`, so the two cannot disagree. An applied request records who wrote it as "Joseph, for schedule <id>" or "Joseph, for task <name>", which `get_widget` and `list_widgets` give; the card showed it too until PR #128.

- Workers get `widget_schema`, `get_widget` (read only, marked as data) and `request_widget_change`, and `complete_task` takes `widget_requests`. Each request is checked when it is made. It becomes a `widget_requested` event in the task's log, which holds the request, and Joseph gets a `widget_request` report with a summary but not the data.
- Joseph's `apply_widget_request` applies a stored request by id, or rejects it, and records who asked.
- Rate limits: one tool write a second for each widget, and 10 requests a minute and 256 KB a request for each task.
- Joseph's instructions on judging requests as it judges memory suggestions.

Acceptance: a scheduled task feeds a widget without the data passing through Joseph's context, and a malformed request is refused to the task at once.

### Phase 3: feeder schedules apply directly (question 2)

Built (`Joseph.Widgets.Requests.feeder/1`). `fed_by` is a server field in the front matter, which only `create_widget` and `update_widget` set (left out, it stays; `null` clears it); it is not part of the spec, so a task's spec, request or Joseph's edit of a request cannot carry it, and the answer warns Joseph when no such schedule exists or it starts no task. A `set_data` or `append_data` request is applied at once when all of these hold: it is made in the task's own session process, so the task is open; the task is a worker whose server-set `origin` is `schedule/<id>`; the schedule exists, starts a new session and is not paused; the task is its latest run (`last_session_id`), started by the schedule's file as it is now (`last_session_version`); and the widget's `fed_by` is that schedule. All of it is checked again under the widgets lock as the write is made, and a schedule is changed, paused, deleted or fired under the same lock. Deleting a schedule removes its row, so a schedule made again under the same id gives no earlier run its right to write. Anything else, from that task or any other, is a request for Joseph. An applied write is a `widget_requested` event with `applied: true`, its version and `by`, never the data; it is held to one write a second for each widget (refused with `rate_limited` for the task to send again) and counts towards the task's requests a minute. Joseph gets no report for it: the `task_completed` (or `task_failed`) report lists the latest 20 in `widgets_applied`, with `widgets_applied_more` for the rest. The write records who wrote it as "schedule <id>", and `WIDGETS.md` names each widget's feeder.

- `fed_by` in the front matter, set only by Joseph. `set_data` and `append_data` from a task fired by that schedule apply at once, and Joseph's report says they were applied.

### Phase 4: arrange

Built.

- `layout.json` in the `widgets/` folder (`Joseph.Widgets.Layout`): the order, and for each widget the width Garth chose (`half` or `full`, or none for the spec's `size`) and whether it is hidden. `Joseph.Widgets.list/0` gives the widgets in that order, with the ones it does not name after it, oldest first, so a new widget goes to the end. `Joseph.Widgets.arrange/2` applies changes (move up or down among the shown widgets, move to a place, an order, a width, hidden) under the folder's lock and writes the file whole, so two pages arranging at once each keep the other's change. Arranging is not a change to the spec: no version moves. A deleted widget keeps its entry, so that it comes back where it was, shown; entries for widgets gone for good are dropped at the next write. `WIDGETS.md` follows the order and marks a hidden widget.
- The Arrange mode in the overlay, on a desktop and in the phone's sheet: an Arrange button in the fixed header (a toggle, `aria-pressed`, "Done" while on), and on each card buttons to move it up and down, Wide (a toggle, shown only where there are two columns), Hide and Delete, which asks first in the card with Keep and Delete. On a desktop a card can also be dragged by its grip (`WidgetsArrange` hook, no library); the grip is not drawn for a touch screen, where a drag fights the scroll. Hidden and deleted widgets are in folded lists at the end, with Show and Restore. Outside Arrange mode a line says how many widgets are hidden.
- Each card has "Ask Joseph about this", which closes the overlay and puts "About the widget `<id>` (<title>): " in the conversation's message box, going to the conversation first from any other page. Nothing is sent.
- Accessibility: every control is a labelled button, in reading order. After each change the server says what happened in a polite live region ("Fitness moved up, now 1 of 4.") and where the focus goes, so the focus stays on the button that moved a card, goes to Keep when a delete asks, and to the Hidden or Deleted list after a hide or delete. Move up at the top and move down at the bottom stay focusable, marked `aria-disabled`. Wide shows its state with a tick and a ring as well as a fill. `dev/screenshots/run.sh arrange` takes the pictures and checks the focus order, a keyboard move, a drag and the contrast of the text in Arrange mode from the screenshot's pixels.
- `Joseph.Widgets.UserActions` records each of Garth's arranges, deletes and restores as a `widget_changed` event in Joseph's log, with `by: "user"` and the device. A delete also sends Joseph one `widget_deleted` report (question 5) with the widget's id, title, the start of its notes (which say what feeds it), its `fed_by` and where it went, so that Joseph can offer to stop its feeder. Hide sends nothing.
- `arrange_widgets` for Joseph (see above), with an idempotency `key`. `list_widgets` gives each widget's width and whether it is hidden, in Garth's order.

### Images (beside phase 4)

Built, from Garth's request of 13 December 2026 ("lets add the option for widgets to show images"), with `Joseph.Widgets.Images` and `JosephWeb.WidgetImageController`.

- The node `image`: `source` (an image's name such as `radar.png`, or a binding to a string value holding one, so the data can switch pictures), `alt` (required, a line of up to 200 characters, or a binding), `decorative` (`true` only with `alt` `""`, and an empty `alt` only with it), `caption` (shown in a `figcaption`), `fit` (`contain`, the default, or `cover`), and `aspect` (`1:1`, `4:3`, `3:2`, `16:9`, `21:9`, `3:4`, `2:3`, `9:16`) or `height` (`s`, `m`, `l`), not both. Without either the frame takes the picture's own shape, read from its header, so the card does not move as it loads, and is never taller than 20rem. A name with no image yet shows an empty frame labelled for screen readers.
- Images are data, like values: `images` in `set_widget_data` and `append_widget_data`, and in a task's `set_data` and `append_data` requests, maps a name to a file's address in a files area, or `null` to remove it. The bytes are copied to `widgets/<id>/images/<name>` and described in `data.json`'s `images` (type, bytes, width, height, SHA-256), so a picture outlives a change of spec, goes with the widget to `.deleted/` and back, is backed up with the vault, and stays when the task's files are deleted.
- Where the bytes come from. Two sources were weighed: a picture in the widget's own folder, and a pointer to a task's files area. The widget's folder is the simpler safe one: one route serves one folder, the limits count the bytes, and nothing breaks when a files area is deleted. A files area is still how a picture gets in, since tasks already put what the user should see there and Joseph has no files of its own. A task names a file in its own files area only, by path or address; Joseph may name any task's, by address. An address with another host, a scheme other than `http` or `https`, `..` or a link on the way is refused. A request is checked when it is made and the file is read again when Joseph applies it, so a file deleted in between fails the apply, which Joseph may retry or reject. A feeder's images apply at once with its data.
- Checks. The type comes from the magic numbers, never the name, and the name's extension must match it (`.jpg` or `.jpeg` for JPEG). Width and height come from the header (a JPEG's start-of-frame segment, the three kinds of WebP chunk), and a side over 4,096 pixels is refused, which keeps out pictures that would cost a phone too much to decode. 2 MB an image and 10 a widget, and every image counts towards the widget's 8 MB and the 200 MB in all. Refused whole, never trimmed. `alt` and `caption` are spec text or values, so the secret check covers them.
- Serving. `GET /widgets/<id>/images/<name>` in the `:require_device` pipeline serves only an image that `data.json` describes, read without following a link and checked again, with `Content-Type` from its bytes, `X-Content-Type-Options: nosniff`, `Content-Security-Policy: default-src 'none'; sandbox` and `Cross-Origin-Resource-Policy: same-origin`. The card's address carries `?v=` and the start of the SHA-256: when it matches the image now, the browser may keep it for a week; otherwise it is `private, no-cache` with the SHA-256 as ETag. A changed image has a new address.
- Not done: an animated GIF plays whatever the reader's reduced-motion setting, since a browser cannot pause one; the picture never goes into a push notification, as no widget does.

### Phase 5: hand edits

Not built.

- A reader that polls the folder every five seconds, as `Joseph.Schedules.Store` does, keeps the last good version of each widget, puts problems on the card and in `list_widgets`, records `widget_changed` with `by: "file"`, sets the unseen mark, and limits broadcasts to four a second for each widget.

### Phase 6: input that wakes nobody

Not built.

- `button`, `toggle`, `select` and `number`, with `store` and `record` only. Action ids from the browser, the version check and the two seconds of disabled inputs after a spec changes, the device check on every event, rate limits, and `widget_action` events.

This phase can move ahead of phase 5 if Garth wants the water button sooner.

### Phase 7: input that wakes an agent, and the rest

- Not built: `ask_joseph` and `run_schedule` with manual schedules (`manual: true`), `list_widget_actions`, `ack_widget_action`, `op: "ack"`, the pending states, `ack_timeout` and the confirmation dialog in the server's own words.
- `progress` as a ring or gauge, `area` charts, buckets and aggregation, and the `widget_stale` report. Built, ahead of the rest of the phase:
  - `progress` takes `style`: `bar` (the default), `ring` (a circle from the top, clockwise) or `gauge` (an open arc of 240 degrees). Both keep the bar's `value`, `max`, `marks`, `segments`, `thresholds`, `over` and its stretch past `max`; the share of `max` is in the middle, and the figure, the marks and the line that says how far the value is from them sit beside it. The dial is a `meter` with the bar's `aria-valuetext`. A value past twice `max` fills the dial with its end drawn in dashes.
  - `chart` takes `kind: "area"`, a line filled down to zero, and `stack: true` for areas and bars (refused with a line chart). Stacked series are added at each time any of them has a point, a series with no point there counting as 0, which suits bucketed series.
  - `chart` and `sparkline` take `bucket`, `{"every": "1d", "op": "sum"}`, gathered in the widget's `tz` (`Joseph.Widgets.Bucket`). Days and weeks run from local midnight, weeks from Monday, and runs of several days or weeks count from Monday 3 January 2000. A part of a day must divide a day, and is a period of the clock: in the hour repeated when the clocks go back an hour's bucket is two buckets, and a bucket whose start the clocks skip begins when they change. `op` is `sum`, `avg`, `min`, `max`, `last` or `count`. A bar chart gets a slot for every bucket in its window, so a day with no points is a gap.
  - The `widget_stale` report: once for each stale episode, which ends when new data arrives, with the widget, `stale_after`, when and by whom it was last updated, `fed_by` where the widget has one, and its notes (`Joseph.Widgets.Stale`). `run.sh charts` in `dev/screenshots` photographs a ring, a gauge, daily totals and a stacked area.

If this phase grows past the limit, it splits at the line between actions and display.
