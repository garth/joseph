# README screenshots

The pictures in `docs/screenshots/` are taken from a development server
filled with made-up demo data. This folder holds everything needed to take
them again.

## Retaking them

From the repository root:

```sh
dev/screenshots/run.sh              # all thirty-two, and two checks
dev/screenshots/run.sh session      # one, by name
```

A run with no name also runs the `layout` and `toggle` checks described
below, and writes the `widgets-single-*` pictures of `layout` beside the
others.

The script:

1. makes a temporary folder and points the database, every `JOSEPH_*`
   location, the MCP socket and the tmux server at it (`env.sh`), with
   Joseph, Codex, Copilot and the usage readings turned off;
2. creates the database and fills it with `seed.exs`;
3. starts `mock-agent.sh` in a tmux session named after the running task, so
   the session page has a terminal to show;
4. starts `mix phx.server`, logs in with `bin/joseph login`, and photographs
   each page with `shots.mjs`;
5. turns every PNG it took into WebP with `cwebp` and writes them to
   `docs/screenshots/`, so commit only the ones the README uses;
6. stops the server (by the PID listening on its port) and its tmux server,
   and removes the temporary folder.

It does not touch an installed service or your own `joseph_dev.db`. A run
takes about half a minute once the project is compiled.

Look at every picture before you commit it. Clock times change from one run
to the next; anything else that changes should be a change you meant.

For any other page, or a change `run.sh` has no picture of, `look.mjs`
photographs pages of a development server you started yourself. The skill
`run-joseph-locally` (`.claude/skills/`) has the steps.

### What it needs

| Need | Where it comes from | To change it |
| --- | --- | --- |
| Elixir, the project's deps, tmux, curl, `ss` | the development environment | |
| Node and npm | the development environment | |
| `playwright-core` | `npm install` into `dev/screenshots/node_modules` on the first run | |
| Chromium | the newest `~/.cache/ms-playwright/chromium-*/chrome-linux64/chrome` (`npx playwright install chromium` puts it there) | `CHROMIUM_PATH=/path/to/chrome` |
| `cwebp` | `cwebp` on the `PATH`, or else `nix shell nixpkgs#libwebp` | `CWEBP="cwebp"` (or any command that takes cwebp's arguments) |
| A free port | 4555 | `SCREENSHOTS_PORT=4600` |

Other settings: `SCREENSHOTS_OUT` writes the WebP files somewhere other than
`docs/screenshots/`, and `SCREENSHOTS_KEEP=1` keeps the temporary folder,
with the server's log and the raw PNGs, for a look afterwards.

`run.sh charts` seeds three more widgets (a ring and a gauge, meals logged
one at a time drawn as daily totals, and nights of sleep as a stacked area)
and photographs them alone in the overlay, light and dark, on a desktop and a
phone, as `widgets-charts-*`. Those pictures are not in the README; set
`SCREENSHOTS_OUT` (and `SCREENSHOTS_KEEP=1` for the PNGs) to put them
somewhere else.

`run.sh images` seeds three widgets with pictures, which the seed draws as
PNGs itself (a made-up landscape in its own shape with a caption, a made-up
rain map in a square frame bound to a value, and a frame with no picture
yet), and photographs them alone in the overlay, light and dark, on a desktop
and a phone, as `widgets-images-*`. It fails if a picture does not load or
runs past its card. Those pictures are not in the README either.

`run.sh bars` seeds four widgets with a bars node, nutrients off pace with
no bars, two, five (one past the scale) and the five stood up, and
photographs them alone in the overlay, light and dark, on a desktop and a
phone, as `widgets-bars-*`, with each card on its own as
`widgets-bars-<label>-<id>`. It fails if a track or a label runs past its
card. Those pictures are not in the README.

`run.sh tabs` seeds a widget with a tabs node, nutrients off pace for
today and the last 7 days, and photographs the card alone in the overlay,
light and dark, on a desktop and a phone, once with each tab chosen, as
`widgets-tabs-<label>-today` and `-week`. It checks the arrow keys, that
the choice outlives a reload and, through `elixir --rpc-eval` on the server
as `run.sh motion` does, that it outlives a change to the widget's data.
It fails if a tab runs past the card or is under 44 pixels tall on a phone.
Those pictures are not in the README.

`run.sh topics` photographs the topic picker open, the conversation
filtered by a topic and the dot on the topic button (a message sent from
another page in All topics, which has no topic yet), light and dark, on a
desktop, a phone and a 320-pixel phone, as `topics-*`. It also takes the
open list on a phone on its side (`topics-open-landscape-*`), where the
options scroll inside the list, and after the conversation has been
scrolled back (`topics-open-scrolled-*`), and the toolbar at 320 pixels with
all topics and with one in view (`topics-all-320-*`,
`topics-filtered-320-*`). It gives Joseph's
session a mock terminal, since sending a message fails a session with no
agent. It fails if the open list does not put the focus on
the chosen topic, Escape does not give it back to the button, an option is
under 44 pixels tall on a phone, or the header overflows at 320 pixels.
Those pictures are not in the README.

`run.sh topic-colours` photographs the conversation and the task list
coloured by topic, light and dark, on a desktop, a phone and a phone with
the task sheet open, as `topic-colours-*`. Those pictures are not in the
README.

Some names run checks and not only photographs: `run.sh toggle` taps the
header's widgets and usage buttons on a desktop and a phone and fails if an
open panel does not close and stay closed, and `run.sh layout` puts one
full-width widget alone in the overlay and fails if its footer is covered or
the body scrolls with everything fitting. `LAYOUT_ENGINES=webkit,firefox`
adds those browsers when Playwright has them. Its pictures,
`widgets-single-*`, go to the output folder with the rest, and the raw PNGs
stay in the temporary folder with `SCREENSHOTS_KEEP=1`. `SINGLE_SUFFIX` goes
after `widgets-single` in those names, so that a run before a change and a
run after it can share one output folder (`SINGLE_SUFFIX=-before`).
`run.sh arrange` photographs the widgets' Arrange mode in both themes on a
desktop and a phone (`widgets-arrange-*`, with a delete being confirmed and
with the Hidden and Deleted lists open), and fails if the focus order from the
keyboard is wrong, a move made with the keyboard loses the focus or is not
announced, a drag moves nothing, or any text in Arrange mode is below 4.5 to 1,
measured from the screenshot's pixels. It puts back what it changed. Its
pictures are not in the README, so give it a `SCREENSHOTS_OUT` of its own.

`run.sh paging` seeds more tasks than one page holds, with a task that waits
for an answer on a later page, and photographs the task list on its first
page (`paging-*`): on a desktop and a phone in both themes, the list alone
(`paging-list-desktop-light`), the list grouped by status
(`paging-grouped-*`), and the list's header at 320 pixels
(`paging-header-320-*`), where it fails if a button is under 44 pixels
square or the page is wider than the screen.

`run.sh pager` photographs the pager's colours on the middle of three
pages, on a desktop and a phone in both themes (`pager-*`), with close-ups
of the pager (`pager-close-*`) and of the phone's tasks button
(`pager-toggle-*`) among the raw PNGs. It seeds 45 tasks, with tasks that
run on both sides of the middle page and none that waits for the user, so
both buttons are blue (`SEED_PAGER=blue`, the default for this name). Run
it with `SEED_PAGER=1` for tasks that wait on both sides too, which turns
the buttons yellow.

`run.sh groups` photographs the grouped task list on a wide screen and a
phone (`groups-*`): the default view, the Finished group closed
(`/?collapsed=finished`) and the Archived group opened
(`/?expanded=archived`), in the light theme, and the last of those on a
desktop in the dark theme. Those pictures are not in the README.

`run.sh workspaces` photographs the workspaces overlay with the first
repository's worktrees opened, light and dark, on a desktop and a phone
(`workspaces`, `workspaces-dark`, `phone-workspaces`,
`phone-workspaces-light`). The demo repositories are empty folders, so the
sizes read 0 B, and those pictures are not in the README.

`run.sh motion` records the task list's motion (the `TaskMotion` hook in
`assets/js/task_motion.js`): a task added, the same task moving from Active
to Finished, and that task archived from its card. It writes
`motion-desktop.webm` (1280 × 800, light) and `motion-phone.webm` (390 × 844,
dark, tasks sheet open), then goes through the same steps again and takes a
PNG of each change with its animations held part way through
(`motion-<device>-added`, `-moved`, `-archived`). The tasks are changed live
on the server: for this name only, run.sh starts the server as the Erlang
node `shots<port>@localhost`, listening on 127.0.0.1 alone with a cookie
made for the run, and `motion.mjs` sends it code with `elixir --rpc-eval`.
Then it records the conversation's motion (the same `ListMotion`, run by
the `ScrollBottom` hook): a message from Joseph, one the user sends from the
box and Joseph's answer, each growing in with the list keeping to its end,
as `messages-desktop.webm` and `messages-phone.webm`, and PNGs held near the
start of each (`messages-<device>-joseph`, `-user`, `-answer`, with
`-before` and `-after` for the first). Run with `MOTION_ONLY=tasks` or
`MOTION_ONLY=messages` for one of the two. Joseph's session gets a mock
terminal, as for `run.sh topics`, so that the user's message can be sent.
Everything goes to `MOTION_OUT` (by default `motion/` in the run's
temporary folder, so set `SCREENSHOTS_KEEP=1` or a `MOTION_OUT` of your own)
and nothing to `docs/screenshots/`.

`run.sh scroll-end` checks that the conversation ends at its very end after
new messages, on a desktop and a phone: a short and a tall message from
Joseph, Markdown with a code block, a picture that loads 700 ms late, two
messages sent together and one the user sends. After each it prints how far
the list is from its end, which must be 0, and it fails when any is not.
It records `scroll-end-desktop.webm` and `scroll-end-phone.webm` into
`MOTION_OUT`, as `run.sh motion` does (`scroll_end.mjs`).

Both run in Chromium. `MOTION_BROWSER=webkit` runs either in Playwright's
WebKit, the engine of every browser on an iPhone.

Two more names take pictures for a check by eye after a change, and neither
set is in the README: `run.sh headers` photographs the phone header alone at
280, 320, 360 and 430 pixels wide, and at 320 with the text one and a half
times larger, on the dashboard and the Memory page, and prints how far the
header overflows (`header-*`); `run.sh bubbles` photographs the conversation
with the user's bubbles before and after the change to the accent gradient
(`bubbles-*`).

## The pictures

| Name | Page | Size |
| --- | --- | --- |
| `dashboard` | `/` | 1440 × 1000, light |
| `session` | the running pricing-page task | 1440 × 1000, light |
| `schedules` | `/` with the schedules overlay open on `weekly-deps` | 1440 × 1000, light |
| `memory` | `/?memory=1` with a memory open | 1440 × 1000, light |
| `phone` | `/` | 390 × 844 at 2x, dark, touch, saved 585 wide |
| `phone-tasks` | `/` with the tasks sheet open | as `phone` |
| `phone-menu` | `/` with the menu open | as `phone` |
| `usage` | `/` with the usage panel open | 1440 × 1000, light |
| `usage-dark` | `/` with the usage panel open | 1440 × 1000, dark |
| `phone-usage` | `/` with the usage sheet open | as `phone` |
| `phone-usage-light` | `/` with the usage sheet open | as `phone`, light |
| `widgets` | `/` with the widgets overlay open | 1440 × 1000, light |
| `widgets-dark` | `/` with the widgets overlay open | 1440 × 1000, dark |
| `phone-widgets` | `/` with the widgets sheet open | as `phone` |
| `phone-widgets-light` | `/` with the widgets sheet open | as `phone`, light |
| `widgets-scrolled`, `widgets-scrolled-dark`, `phone-widgets-scrolled`, `phone-widgets-scrolled-light` | the widgets overlay scrolled down, so the fixed header shows over moved cards | as the shots above |
| `history` | `/?history=1`, the overlay | 1440 × 1000, light |
| `history-dark` | `/?history=1`, the overlay | 1440 × 1000, dark |
| `history-conversation` | `/history/1`, an earlier conversation | 1440 × 1000, light |
| `history-conversation-dark` | `/history/1` | 1440 × 1000, dark |
| `phone-history` | `/?history=1`, the overlay | as `phone` |
| `phone-history-light` | `/?history=1`, the overlay | as `phone`, light |
| `phone-history-conversation` | `/history/1` | as `phone` |
| `phone-history-conversation-light` | `/history/1` | as `phone`, light |
| `settings` | `/?settings=1`, the overlay | 1440 × 1000, light |
| `settings-dark` | `/?settings=1`, the overlay | 1440 × 1000, dark |
| `phone-settings` | `/?settings=1`, the overlay | as `phone` |
| `phone-settings-light` | `/?settings=1`, the overlay | as `phone`, light |
| `phone-settings-end` | `/?settings=1`, scrolled to the logged-in browsers | as `phone` |

The README shows `history-conversation` and `phone-history`; the other
history pictures are there to check both themes at both sizes. The same goes
for `widgets`, which the README shows, and the other widgets pictures. The
seed marks the widgets as seen, so the widgets button has no dot in any
picture; `WIDGETS_UNSEEN=1 dev/screenshots/run.sh` leaves them unseen. The
README shows none of the settings pictures, which are there to check the
overlay; `run.sh settings` takes all five.

Desktop pictures are saved at quality 88 and phone pictures at 85.

## Adding one

1. If the page needs data the demo lacks, add it to `seed.exs`, or a file
   under `fixtures/`. Anything relative to now is written with `ago.(minutes)`,
   so times stay plausible whenever the run happens.
2. Add a `shot(name, path, options, action)` line to `shots.mjs`. The
   options are `viewport`, `dpr`, `mobile` and `scheme`; the action is an
   async function that gets the Playwright page before the picture is taken.
   Names that begin with `phone` are scaled to 585 pixels wide.
3. Run `dev/screenshots/run.sh <name>`, look at the result, and use
   `docs/screenshots/<name>.webp` in the README with alt text.

## Only made-up data

Everything in these pictures is public once it is pushed. Use invented data
only: no real names, customers, email addresses, hostnames, tokens, paths
from a real machine or text copied from real tasks. Paths look like
`/srv/joseph/...`, links point at `git.example.com`, and people, studios and
projects are fictional. Never take the screenshots from an installed server
or from a development database with real work in it.
