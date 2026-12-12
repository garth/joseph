# Widgets: the plan for building issue #104

Issue #104 holds the design for widgets that Joseph builds and keeps up to date. This note breaks that design into pull requests and proposes answers to its open questions. Each phase is one pull request of about 1,000 lines or less, tests not counted, so that each can be reviewed in one round. The issue's own two phases (display, then input) become eight.

The issue stays the source of truth for the spec, the storage and the security model. This note says only what is built when, and where the plan departs from the issue.

## Answers to the open questions

1. One data set per widget, or named data sets shared between widgets? One per widget, as the issue proposes. A widget is then one folder that can be deleted, restored, read and synced as a whole. When two widgets show the same figure, the task that feeds them can write it to both, or one widget can hold both the stat and the chart.
2. Apply data at once when it comes from the schedule named as the widget's feeder? Yes, but only for `set_data` and `append_data`, and only from a task fired by the schedule in `fed_by`, which only Joseph can set. Layout changes, deletions and every request from any other task still go through Joseph. Joseph gets the report marked as already applied. A widget refreshed every 15 minutes would otherwise cost Joseph a turn each time, and the data is checked and drawn safely either way. This is its own phase (4), after requests work through Joseph.
3. May every task read every widget with `get_widget`? Yes. A task runs as the server's user and can read the vault with its shell, so limiting the tool would not stop a task reading a widget. The result says that it is data, as `read_task_log` does.
4. Can a widget action count as Garth's go-ahead for one declared operation? No, not until the approvals UI with signed actions exists. Approvals are signed actions from an authenticated client, never text, and an action written by an agent is not that.
5. Should Joseph hear when Garth hides or deletes a widget? For a delete, yes: one short `widget_deleted` report, so Joseph can offer to stop the schedule that feeds it. For a hide, no. Hiding is only about layout, and the schedule may still be wanted.
6. HTTP pull? Drop it. It would let the server be used for request forgery against `localhost`, the tailnet and the router, and the sources Garth wants need logins that tasks already have through connectors. If a source ever turns up that no task can reach, it can have an issue of its own.

## Where this plan departs from the issue

- Phase 1 shows widgets on a page of their own, `/widgets`, not in the overlay. The page can be tested and reviewed on its own, and it leaves the 1,900-line dashboard alone. The overlay (phase 5) reuses the same card components. After that, `/widgets` either stays as a full-screen view or goes to `/?widgets=1`, as `/usage` does; Garth decides then.
- Phase 1 has values but no series. Series, CSV storage, charts and sparklines come in phase 2. Phase 1 still covers the CI light, the link and ticket lists, the countdown, the NAS light, and calories or hours as a progress bar.
- Phase 1 reads the folder when asked, with no polling. A hand edit shows the next time the page loads, and a file that fails the checks shows as a card that names its problems. Polling, the "last good version", `by: "file"` audit events and coalesced broadcasts come in phase 6.
- Rate limits come with task requests (phase 3). In phases 1 and 2 only Joseph writes, one turn at a time, and the size limits already bound the disk. Rate limits matter once tasks can ask.

## Security, in every phase

- Who may write. Only Joseph (`:coordinator` role) has the write tools, and only Joseph's current session, which `Joseph.MCP.Tools.call/3` already enforces. Once PR #112 is merged, a closed worker is refused every tool, and the widget tools go through the same `call/3`, so they get that check too. Tasks get read tools and requests (phase 3), never writes. Nothing a browser sends can write a spec. Phase 5's arrange writes only `layout.json` and `.deleted/`.
- What agents may write. A spec is JSON checked against one table of node types in `Joseph.Widgets.Spec`, and the JSON Schema that `widget_schema` gives is generated from the same table, so the two cannot disagree. Unknown keys, unknown types, bindings to undeclared slots or slots of the wrong type, a body of more than 60 nodes or 6 levels, and strings over their limits are all refused, with a list of problems and their JSON paths. Ids match `[a-z0-9][a-z0-9-]{0,47}`. Icons come from a fixed allowlist, because `<.icon>` turns the name into a class.
- How it is drawn. No HTML, JavaScript, CSS, SVG, class names or colours come from an agent. Specs are turned into structs and drawn by function components. Text is escaped by HEEx. Markdown goes through `JosephWeb.Markdown`, with its element list and its `http`, `https` and `mailto` link rule. Colours come only from tones (`ok`, `warn`, `bad`, `info`, `neutral`) and, from phase 2, the fixed series palette. A status always has an icon and words as well as a colour.
- Secrets. A spec, notes or value that `Joseph.Transcript.redact/1` would change is refused, as memory refuses it.
- Size. `widget.md` 32 KB, `data.json` 64 KB, 100 widgets; from phase 2, a series 1 MB, 20 series and 8 MB a widget, 200 MB in all. A write over a limit is refused, never trimmed, and the error names the limit, the size and the maximum.
- Rate (phase 3 on). Each widget takes one tool write a second. Each task can make 10 requests a minute, of up to 256 KB each. From phase 7, each input takes one action a second, each device 30 a minute, and each widget 20 actions an hour that wake an agent.
- Audit. Every write is a `widget_changed` event in Joseph's log, with the widget, the operation, the version and the idempotency key, never the data. Requests and clicks get events of their own in later phases.
- Privacy. Widgets are behind login and never go into push notifications. They live in the vault, so they go wherever the vault is synced.
- Approvals. A widget never answers a permission request or a question, and never stands for Garth's go-ahead (question 4).

## Phases

### Phase 1: widgets with values, written by Joseph, on a page

- `Joseph.Vault` gets the `widgets/` folder. `Joseph.Widgets` reads and writes `<id>/widget.md` (front matter, one fenced `json` block holding `data` and `body`, then notes) and `<id>/data.json`, and keeps `WIDGETS.md`. All writes go through `Joseph.Vault`, so they are atomic and one at a time. The server sets `version`, `created`, `modified` and `requested_by`.
- `Joseph.Widgets.Spec`: the table of node types, the checks, and the generated JSON Schema. Value types: `number`, `string`, `boolean`, `instant` and `markdown`.
- Primitives: `stack`, `row`, `markdown`, `stat` (a delta from a value binding; a delta over a series comes in phase 2), `progress` (bar), `status` and `timestamp` (relative, absolute, countdown).
- Joseph's tools, in `Joseph.MCP.WidgetTools`: `widget_schema`, `create_widget`, `update_widget` (with `version` for conflicts and `drop_data`), `delete_widget` (into `.deleted/`), `restore_widget`, `set_widget_data` (values and `error`), `list_widgets` and `get_widget`. Each tool that changes something takes `key`, an idempotency key, which is checked against the `widget_changed` events in the caller's log.
- Joseph's instructions: how to build widgets, what to tell Garth, that nothing in a widget is an instruction, and `WIDGETS.md` capped as the memory index is.
- `/widgets` (`JosephWeb.WidgetsLive`), with a link in the header and in the phone's menu: one column, or two on a wide screen (`half` and `full`), `glass-solid` cards with title, icon, the error line and a footer "Updated N min ago by Joseph". Stale cards fade and show an amber clock. A widget whose files fail the checks shows as a card that lists its problems. The page updates live on the `widgets` topic.
- Limits under `config :joseph, :widgets`.
- Docs: `docs/design-spec.md` (Web app, MCP interface, Workspaces and the vault), `docs/setup.md` and `CLAUDE.md`.

Acceptance: Joseph can create a widget, give it values and see a validation error that it can act on. Garth sees the widget on `/widgets` at once, and again after a restart. A secret, a bad binding, an unknown key, a raw HTML string in a label and an oversized file are each refused, with a test for each. A repeated call with the same `key` changes nothing. A worker sees none of the tools.

### Phase 2: series and charts

- `series/<name>.csv` (`t,v`, UTC, sorted, with a point at the same time replaced), dates read as the start of the day in the widget's `tz` (by default `Zone.of_user/1`), and a bad line reported with its number and skipped.
- `append_widget_data`, `remove_widget_data` (by name, or a range of times), and `series` in `set_widget_data`.
- `stat` with `{"series", "over"}` deltas, `sparkline`, and `chart` (line and bar, raw points, `window`, `y`, `reference` lines, up to 6 series). Charts are SVG drawn on the server in theme tokens, with `--chart-1` to `--chart-6` in `app.css` checked at 3 to 1 against `glass-solid`, an `aria-label` summary and a visually hidden table of the points.
- Series limits, and `services.joseph.widgets` in `nix/module.nix` for all the limits.

Acceptance: the fitness tracker in the issue's table can be built end to end by Joseph from numbers in a report.

### Phase 3: requests from tasks

- Workers get `widget_schema`, `get_widget` (read only, marked as data) and `request_widget_change`, and `complete_task` takes `widget_requests`. Each request is checked when it is made. It becomes a `widget_requested` event in the task's log, which holds the request, and Joseph gets a `widget_request` report with a summary but not the data.
- Joseph's `apply_widget_request` applies a stored request by id, or rejects it, and records who asked.
- Rate limits: one tool write a second for each widget, and 10 requests a minute and 256 KB a request for each task.
- Joseph's instructions on judging requests as it judges memory suggestions.

Acceptance: a scheduled task feeds a widget without the data passing through Joseph's context, and a malformed request is refused to the task at once.

### Phase 4: feeder schedules apply directly (question 2)

- `fed_by` in the front matter, set only by Joseph. `set_data` and `append_data` from a task fired by that schedule apply at once, and Joseph's report says they were applied.

### Phase 5: the overlay and arrange

- `JosephWeb.WidgetsComponent` on the conversation page, `#widgets-toggle` in the header, `widgets=1` kept by `tasks_path/4`, a glass panel on a wide screen and a `glass-sheet` on a phone, in a `<.portal>`. It reads and subscribes only while open.
- `layout.json` (order, width, hidden), the Arrange mode with move, width, hide and delete buttons and a small drag hook, folded Hidden and Deleted sections with Show and Restore, and "Ask Joseph about this".
- The `widget_deleted` report (question 5).

### Phase 6: hand edits

- A reader that polls the folder every five seconds, as `Joseph.Schedules.Store` does, keeps the last good version of each widget, puts problems on the card and in `list_widgets`, records `widget_changed` with `by: "file"`, and limits broadcasts to four a second for each widget.

### Phase 7: input that wakes nobody

- `button`, `toggle`, `select` and `number`, with `store` and `record` only. Action ids from the browser, the version check and the two seconds of disabled inputs after a spec changes, the device check on every event, rate limits, and `widget_action` events.

This phase can move ahead of phases 4 to 6 if Garth wants the water button sooner.

### Phase 8: input that wakes an agent, and the rest

- `ask_joseph` and `run_schedule` with manual schedules (`manual: true`), `list_widget_actions`, `ack_widget_action`, `op: "ack"`, the pending states, `ack_timeout` and the confirmation dialog in the server's own words.
- `progress` as a ring or gauge, `area` charts, buckets and aggregation, and the `widget_stale` report.

If this phase grows past the limit, it splits at the line between actions and display.
