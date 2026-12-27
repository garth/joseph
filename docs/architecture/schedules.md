# Schedules and time

Schedule files, the scheduler, the overlay, and the rules for time and time zones.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## Schedules: `Joseph.Schedules`

### Files, the store and the scheduler

`Joseph.Schedules`: a schedule is `<id>.md` in the vault's `schedules/` folder; `Joseph.Schedules.Schedule` checks a file and `Joseph.Schedules.Store` reads the folder again every five seconds (`config :joseph, :schedules, poll_interval:`), broadcasting `{:schedules_changed, changes}` on the `"schedules"` topic.
The store reads each file through `Joseph.VerifiedFile`, and a file or folder it cannot read keeps the version read before; [subscriptions.md](subscriptions.md#reading-the-folder) has the details, since the subscriptions' folder is read by the same store.
A bad file is listed in `problems/0` and logged, and the others stay in use.
`Joseph.Schedules.Scheduler` fires them: it ticks once a second (`tick:` in the same config, `nil` in tests, which call `Scheduler.run/1` with a time of their choosing) and keeps each schedule's next and last firing in the `schedules` table (`Joseph.Schedules.State`).
A firing whose session does not answer in time stays due and is tried again at the next tick. The text for a session has the key `due:<instant>`, so it is queued once however often it is sent.
A firing that starts a task is not tried again once the start has been asked for, because a second try could start a second task: it is recorded as failed, and Joseph's report says to look for the task first.
A call that goes unanswered anywhere else in a tick is logged, and the next tick carries on.
A firing delegates through the policy with the origin `schedule/<id>`, or sends the text to a session.
`set/3` changes `tz`, `paused` or the workspace's `lane` in a file and leaves the rest alone; only `paused` has a button in the web app, and Joseph moves a zone or a lane by sending the whole schedule again.
A `repo` workspace may name a `lane`; `write/2` and `set/3` refuse one the repository's git mode does not allow, and `problem/1` says when a schedule in use has come to have one (a file edited by hand, or a mode changed since), in which case each firing fails and is reported.
A `new-session` schedule may name `model` and `effort`, which each firing passes to `Joseph.Tasks.delegate/2` as `start_task` does; `problem/1` checks them with `Joseph.Harness.check/3` against the schedule's harness or the policy's default one, so `write/2` refuses a value the harness does not take and a file that has one fails each firing.
On a `create_schedule` replace, a `model` or `effort` left out keeps the schedule's value and JSON `null` clears it (every other key left out goes back to its default); a replace to `send-to-session` drops them, and a kept value the new harness does not take is refused, naming it.
A firing that starts nothing under `when_busy: ask` sends Joseph a `schedule_skipped` report.
Joseph's tools are `create_schedule`, `list_schedules`, `get_schedule`, `pause_schedule` and `delete_schedule`, in `Joseph.MCP.ScheduleTools`.

### The overlay and the header button

`JosephWeb.SchedulesComponent` is the schedules overlay (`#schedules-menu`, `?schedules=1`), and there is no page: `/schedules` goes to `/?schedules=1` through `JosephWeb.RetiredPageController`, keeping `?schedule=<id>`.
It is the shared shell with `toggle={false}` and `anchor="nav-schedules"`, since its header button is the next-schedule button, which draws `OverlayComponents.toggle_attrs/3` from `overlay_open`, which the overlay sends it on open and close; the phone menu's `#menu-schedules` pushes `open`.
The list (`#schedules-list`) has a row for each schedule (`#schedules-item-<id>`) with when it fires, its next and last run, any problem and a pause or resume button (`pause` events), and below it the files that cannot be used, with every reason (`#schedules-problems`).
A row's `#schedules-item-<id>-open` pushes `show`, and the detail view (`#schedules-detail`) has everything in the file: the expression, the zone, the workspace with its lane, harness, model and effort (or the session a message goes to), `report`, `overlap`, `missed`, the problem, and the whole prompt in a `pre`.
It has pause and a delete button with `data-confirm` (`delete` events); Back (`#schedules-back`, the `OverlayBack` hook) and Esc go back to the list, keyed on the label "Back to the list" so that a second Back from the step already left goes nowhere.
What each action did is said in `#schedules-status` (`say/3`).
There is no control for a schedule's zone or lane: changing either is rare, so the user asks Joseph, which sends the whole schedule again with `create_schedule` and `replace: true`.
A row names a schedule's zone only when it is not the browser's (`#schedules-item-<id>-zone`), and then gives the time there as well.
`OverlayFeed` follows the `"schedules"` topic while it is open, and a `refresh` from the next-schedule `on_mount` hook on `:schedule_runs_changed` reads it again too.
`?schedule=<id>` opens that schedule's detail view; old links to one schedule were `/schedules#schedule-<id>`, and since the browser keeps the fragment across the redirect, `assets/js/schedule_link.js` (tested by `assets/test/schedule_link.test.mjs`) turns `?schedules=1#schedule-<id>` into `?schedule=<id>` before `app.js` makes the LiveSocket, which reads the address when it is made.
Both views say when a schedule fires in words from `JosephWeb.ScheduleWords` ("Every Monday at 07:30"), with the raw expression in the row's `title` and in the detail view; a cron expression of a shape it does not cover is shown as it stands.
The tools still give `when` as the expression.
The header's schedules button is `JosephWeb.NextScheduleComponent`, which opens the schedules overlay, a LiveComponent that `Layouts.app/1` renders, so no page passes it anything: from the `sm` width up it shows the next firing (`Joseph.Schedules.next/1`, paused schedules left out) with a countdown (`countdown/2`, and `spoken/2` for the `aria-label`), and below that width the header leaves it out.
The phone's menu has a second instance (`variant: :menu`, id `menu-next-schedule`) that shows the same firing under the word Schedules, and `on_mount/4` sends the time zone to both and a refresh to the header's alone: only the header's reads again (`load/1`) and has the timer, and hands what it read to the menu's row, which reads once when it mounts.
The header's looks again with `send_update_after/4` whenever the countdown's words would change, and its `on_mount/4`, in the `:device` live_session, subscribes the page to `Joseph.Schedules.subscribe_runs/0` (`:schedule_runs_changed`, sent when the scheduler writes a next firing and when the store sees a schedule removed) and passes the device's time zone for the tooltip.

## Time and time zones

Time: every stored instant is UTC and all scheduling arithmetic is done from UTC.
No scheduling code may read the machine's local time or zone, and a test in `test/joseph/schedules/timing_test.exs` looks for calls that would.
`Joseph.Schedules.Cron` reads cron expressions and `Joseph.Schedules.Timing.next/2` gives the next firing, from the clock time and the IANA zone a schedule keeps in `tz`.
A time the clocks skip fires once at the change, and a time that comes twice fires once at the first, unless the cron hour is `*`.
`Joseph.Schedules.Zone` wraps the zone database, which is the `tz` package with the IANA data compiled in, so a release needs no network for it; update the package to update the data, and pass `Zone.database/0` to any `DateTime` call that takes a zone, since no global database is configured.
The user's zone comes from the browser: `app.js` sends `Intl`'s zone name as the `time_zone` connect param and the `Visibility` hook sends it again, `JosephWeb.Auth` hands it to `Joseph.Auth.report_time_zone/2`, and it is kept on the device row.
`Zone.of_user/1` picks the zone for a schedule made without one: the device that sent the last message, then the latest report, then `JOSEPH_DEFAULT_TIME_ZONE`.
The web app renders instants in UTC and the `LocalTime` hook rewrites them in the browser's zone.
