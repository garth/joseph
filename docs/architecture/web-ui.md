# The web UI

The pages, the dashboard and its task list, motion, the phone layout, the liquid glass look, the on-screen keyboard and the wake lock.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## Pages, the dashboard and the task list

### Pages and the settings overlay

Web UI: `JosephWeb.DashboardLive` (the conversation with Joseph, permission requests, tasks; what Joseph says is rendered as Markdown by `JosephWeb.Markdown`, which lets through a fixed set of elements and only `http`, `https` and `mailto` links) and `JosephWeb.SessionLive` (terminal, log, send, cancel, archive).
Every page of the `:device` live session first runs `JosephWeb.StalePage`, which reloads a page whose `app.js` or `app.css` (both `phx-track-static`) is older than the server's cache manifest. Without it, a page open across an update reconnects with the old script and the new markup, and no hook added in the update mounts: on 17 December 2026 that left the push-to-talk list empty in the Android app. `JosephWeb.StalePage.action/2` decides by the connect params. A script from 19 December 2026 on sends `reloaded` (null on an ordinary load) and gets the event `joseph:reload` with the server's version; `assets/js/stale_page.js` then replaces the page with its address as it is at that moment, fragment included and `_reloaded=<version>` added, so the history gains no entry. The reload waits while a dictation started by the assistant gesture is going on or its words are about to be sent (`assistBusy` in `assets/js/assist.js`), because the gesture often wakes a page that has slept through an update. An older script sends no `reloaded`. Its page is left alone when it rejoins (`_mounts` above 0), because that script kept one draft for all tabs and none on a task's page, and it is redirected to `JosephWeb.StalePage.destination/2` when it mounts a page afresh (`_mounts` 0), after the user went to another page. That branch is for the update that brought the new script, and can go once no older page is open. `assets/js/stale_page.js` takes the mark out of the address before the LiveSocket connects and sends it back as `reloaded`. A page that comes back with that version and still has the wrong files (a proxy or a cache serving the old ones) is left alone and a warning is logged, so it cannot reload for ever. A development server has no manifest, so it never reloads; `test/joseph_web/live/stale_page_test.exs` puts one into the endpoint's config, and `assets/test/stale_page_dom.test.mjs` checks the reload in Chromium.
`JosephWeb.HistoryLive` is an earlier conversation; the schedules have no page of their own, only an overlay ([schedules.md](schedules.md)).
The settings are an overlay over every page, `JosephWeb.SettingsComponent` (the header's `#settings-toggle` from the `sm` width up and the phone menu's `#menu-settings`, which push `open` to `#settings-menu`; `?settings=1` opens it, which is where `/settings` leads through `JosephWeb.RetiredPageController`, keeping the other parameters).
It is the shared overlay shell, reads everything afresh each time it opens, and gets the page's device from its `on_mount`.
Its sections are `glass-solid` cards (`.settings-card`) in the overlay's inner block, with every event sent to the component (`phx-target={@myself}`), so a new section goes there and needs nothing from the overlay.
A component's flash never reaches the page, so what an action did is said in `#settings-status` in the fixed header (`say/3`).
The ids of the agent groups begin `settings-` (`#settings-coordinator-form`, `#settings-tasks-model`), because the dashboard under it has `#coordinator-effort` and `#tasks-state`.
The `Notifications` hook sends its events with `pushEventTo(this.el, ...)`, so they reach the component its `phx-target` names.
LiveViewTest cannot reach its forms in the portal, so `test/joseph_web/live/settings_panel_test.exs` sends each form's event with `JosephWeb.OverlayHelpers.push_to/4`.

### Staying at the end, and message motion

The conversation and the log stay at their end as items arrive (the `ScrollBottom` hook).
While the reader is scrolled back they stay put, and a button (`jump_to_end/1`) goes back to the end and counts what has arrived since, leaving out the reader's own messages and the ghosts of items leaving.
The conversation's messages grow in and shrink away as the task list's do: `#messages` has `data-motion`, so `ScrollBottom` runs the same `ListMotion` (animations `message-enter` and `message-leave`), `on` for a live message or one refiled in or out of the view (`add_message/2`, `redraw/2`) and `off` whenever `load_coordinator/2` reads the conversation afresh (first load, a change of filter, a reset).
An item growing in keeps its whole box, which counts towards `scrollHeight`, so while the last item moves `endTop/0` takes the end from where the flow ends, and `follow/1` keeps the list there frame by frame until every running animation of the list's items ends (not only the ones that patch started, since LiveView often patches again while a message grows in) or the reader scrolls back.
While at its end the list also watches each item with a `ResizeObserver` (`watchItems/0`), so a picture that loads late or a reaction added keeps it at the end (`assets/test/message_motion_dom.test.mjs`; `MOTION_ONLY=messages run.sh motion` records it, and `run.sh scroll-end` measures the gap after each kind of message).
`ListMotion` gives the item at the end the `space-y` gap above it too (`frames/3`'s `gap`), so nothing jumps when the last item comes or goes.

### The conversation a page at a time

`#messages` holds the latest `@page_size` (100) messages of what the filter shows, and `load_earlier/2` adds a page above them.
`load_coordinator/2` still reads Joseph's whole log and works out every message the filter shows, as it did, but draws only the page: `shown_ids` holds the number of every shown message, `loaded_from` the number of the first one on the page, and every shown message from there on is on the page (`on_page?/2`).
`:latest` draws the latest page (first load, a change of filter, a reset), `:same` every message from `loaded_from` on (a topic renamed, a message refiled into the middle of the page), so a reader who went back is not thrown forward, and `:keep` leaves the messages alone.
The line that loads earlier messages (`#messages-earlier`, `@earlier`) is an item of the stream, since anything else in a stream's container is never taken away; `head_line/2` puts it first again after a page went in above it (`stream/4` with `at: 0`, newest first) by deleting it and inserting it afresh, because a stream leaves an item that is already on the page where it is, and deletes it for good with the last page; `ScrollBottom`'s `keepFocus()` gives a reader who pressed it with the keyboard the focus on the new one.
A change to a message before the page (`redraw/2`: a reaction, a refiling) changes only the counts: a `stream_insert` of something that is not on the page would put it at the end.
`Joseph.Sessions.events_at/2` reads a page's events by number.

In the browser `ScrollBottom` does the rest (`assets/test/message_paging_dom.test.mjs`, which passes in WebKit too with `DOM_TEST_BROWSER=webkit`).
It presses the line when the reader is within a list and a half of the head (`earlier/0`); the press goes from the line's button and not from `#messages`, because LiveView holds back patches to the element an event came from, as a copy of all its children, until the event is answered.
Items that come in above the first one that was there are not counted as new (`fresh/0`'s `above`), and `keepPlace/0` puts that first item back where it stood: Chromium and Firefox anchor a scrolled list themselves, WebKit does not, and no browser does at a scroll position of 0.
`mark/0` notes where the first item stands after everything that can move it, because a patch has taken its deleted items away before `beforeUpdate` runs.
A reply's quote whose message is not on the page (`followReply` in `assets/js/reply.js`) sends `joseph:show-message`; the list takes it when it has earlier messages, pushes `show_message`, and the server loads back to the message with `@lead_in` before it and answers `messages:show`, on which the list goes to the message, or follows the link to the History page when the filter does not show it.
What this costs the reader is in [using.md](../using.md#tell-joseph-what-to-do): the browser's find-in-page and the scroll bar cover only what is loaded.

### The task list: groups, pages and the pager

Every page needs a logged-in device.
The dashboard lists tasks in groups, twenty to a page, with the page in the address (`?page=2`, `collapsed=` and `expanded=`, below); the page is cut out in the query (`Joseph.Sessions.list_sessions/1` with `order: :grouped`, `:groups`, `:limit` and `:offset`, and `count_sessions/1`).
The list keeps its order whatever waits, and the pager says where the waiting tasks are instead of a notice: the Previous and Next buttons (`page_link/1`, `data-tone`) take the colour of the tasks on any page that way, on every page.
`pager_tones/1` finds the tasks not yet finished (`unfinished: true`) that are not on this page and counts the tasks listed before each (`newer_than:`, in the order in use) to see which side of the page it falls on; yellow (`--glass-warning`, `data-tone="paused"`: a task waiting for input, with an `attention`, queued or starting) beats blue (`--glass-info`, `running`: a task in a turn), the same rule as the dot on the phone's tasks button (`Joseph.Tasks.summary/0`; `tone_of/1`), so idle with nothing outstanding and finished tasks are neither.
Previous has its dot after the label, Next before it (`page_link/1`'s `dot`).
Colour is not the only cue: the button has a dot (`.pager-dot`, pulsing for blue) and an `aria-label` and `title` that say "tasks waiting for you" or "tasks running".
The list is always grouped, with no toggle and nothing saved: `Joseph.Sessions.group/1`, whose SQL twin is `group_rank_sql/0`, kept in step (`group_rank/2` reads the same in Elixir), gives Queued, Active (starting or running), Paused (waiting for input, idle or with an `attention`), Finished (completed, failed or cancelled) and Archived, each newest first, cut into pages across the whole list in SQL.
Every group is open but Archived.
A group's header (`h3#tasks-group-<group>` with the button `#tasks-group-<group>-toggle`, `aria-expanded`, `aria-controls="tasks"` and the count `#tasks-group-<group>-count`) is a stream item, and the whole of it is the button (`toggle_group`, which patches).
The state is the `collapsed` assign, a set of groups, and lives in the address alone: `collapsed=paused+finished` names groups closed that are open by default and `expanded=archived` names Archived opened, so the default address is clean (`collapsed_groups/1`, `group_query/2`; a name that is no group is ignored).
A closed group's tasks are not read (`list_filter/1` passes `groups:` of the open ones), and its header, with the count from `Sessions.group_counts/1`, is placed by `with_headings/2` on the page the tasks before it end on (`closed_page/3`).
`pager_tones/1` and the pages count only the open groups' tasks.
A `status_changed` event reads the page again, since the task may have moved.

### The Needs you group

`JosephWeb.NeedsComponents` draws the group (`needs_group/1`) and keeps the page's assigns for it (`init/1`, `load/2`, `toggle/2`, `collapse/1`, `answered/2`, `refill/3`, `now/2`); `JosephWeb.NeedsActions` sends what is pressed or typed in a row, and `Joseph.Needs` gives the rows ([conversation.md](conversation.md#what-needs-the-user-josephneeds)).
`#needs` is in `#tasks-scroll` above `#tasks`, always on the page and empty when nothing waits, with the `TaskMotion` hook and a `data-motion` of its own, so its rows grow in and shrink away as task cards do.
It is not a stream: the rows are few, and each is drawn from the assigns.
The heading (`#needs-heading`, a level-three heading in the Paused yellow) holds `#needs-toggle`, which folds the group (`toggle_needs`), and `#needs-count`, which is left out at zero.
A row is `#need-q-<id>` for a question, `#need-t-<task id>` for a task, `#need-p-<id>` for a pull request and `#need-c-<chain>` for a paused chain, with `data-need` (the kind) and `data-state` (`open` or `closed`); its ids all begin with the row's.
A pull request's row has the `app-pull-request` icon (`assets/icons/pull-request.svg`), says the number and the checks in its summary (`why/1`, `checks/1`) and, unfolded, has the link (`JosephWeb.JosephComponents.pr_link/1`), `-task`, `-head` with the start of the commit's hash, or `-no-head` while none is known, and `-merge` or `-fix`.
The row's text box is `-box-<n>-<answer id>`, with `-form` and `-words` after that, and sends `answer_need` as the row's own buttons do. Each sends the row's key (`JosephWeb.NeedsActions.key/1`), which has the commit, the question or the pause the row showed, and the server goes by that and never by what the list holds when the tap arrives.
The box is `phx-update="ignore"`, so a change in the list leaves the words being typed alone, with the key they were begun for. `refill/3` gives the row a new box, empty after a send and with the same words after a refusal. The words of a row that has gone are in the flash.
A row whose answer is on its way has `data-answered`, says the answer in `-answer`, offers nothing, comes after the others and is not in `needs_count`.
A row whose answer is unclear has `-doubt`: the words in its box, with `-arrived`, or `-send_again` and `-drop` while the input is held. An answer about an earlier commit or question is named as that and is not put in the box.
A paused chain has `-resume` (**Let them carry on**) and `-end` (**End the exchange**) and no box.
A task at a prompt in its terminal has only the link to its page.
`-toggle` unfolds it (`toggle_need`, `aria-expanded`), `-text` is the whole message through `JosephWeb.Markdown`, `-reactions` are the message's buttons (`JosephWeb.ReactionComponents.reaction_options/1` with `session`, so `react` names the conversation the message is in), `-reply` (**Use the message box**) sends `reply` with the session and puts the focus in the message box, `-show` goes to the message (`/history/<n>?at=<seq>` for an earlier conversation) and `-task` to a task's page.
`needs_open` is `:auto` while the group is empty: `load/2` chooses once, as the first rows come, and unfolds the newest open row while there are three rows at most.
A row that comes later is folded, so it never folds the row being read.
The row goes when `needs_event/2` reads the rows again, on the page that answered as on the others.
`needs_event/2` reads the rows again for the events that can change them (`@needs_events`: Joseph's messages, the user's inputs and what becomes of them, a task's questions and permission requests, and every event that sets or clears `attention`), and `count_waiting/1` sets the yellow number to the rows plus the open permission requests; `tasks_button_label/2` says it in words ("Tasks, 2 needs you").
It also draws again the message of each question of the conversation in use that was settled or opened by the event (`show_question/2`), so the message's buttons follow the row.
A question that was settled without a button has them flat, grey and disabled (`closed` on `reaction_options/1`, from `Joseph.Needs.closed/2`), with a line under them that says how and when (`#messages-<seq>-closed`).
After a tap in a row the page writes "Answered “…”: …" (`answered/2`) or "Sent: …" to `#tasks-action-status`.
`#needs` has `data-guard-taps`: for a second after a patch that adds, removes or reorders its rows, or changes their buttons, `assets/js/tap_guard.js` stops a tap on a `react` button or on anything with `data-need-send` before LiveView hears of it, because another question may have moved under the finger, and says so in `#copy-toast`.
The second begins when the rows move on that page, so it covers a row that left because of another device and a patch that came late.
A click made with a key, which has no `detail`, is always sent, and rows that move because the reader folded or unfolded a group hold nothing back.
The server ignores no answer from a row for coming too soon after another.
`#needs` has `data-keep-focus`, so when the element that holds the focus goes, however its row left, `ListMotion` asks `assets/js/keep_focus.js` for its heir: the first button of the same item if it is still in the group, else of the items after it, else of those before it, else the first of the ids in the attribute that is shown (`tasks-heading`, or `tasks-search-input` while the search covers the heading).
A reply keeps the conversation its message is in (`reply_to` always has `session`).
When the conversation is reset, `keep_reply/1` keeps the reply line if its message is a question that is still open, which then goes out as an earlier conversation's question does, and drops it otherwise.
A reply whose message takes none any more is not sent: `deliver_message/3` looks before the files are taken (`{:settled, socket}`, which `JosephWeb.AttachmentUploads.deliver/5` also answers when the question is settled as the message is sent), keeps the text in the box, takes the reply line off and says so.
A row's card is `glass glass-card` without `glass-solid`, as a task's card is, so that the phone's panel gives it its firm tint.
The rows in Later are kept apart (`needs_later`, soonest first) and drawn after `#needs-later-heading`, whose button `#needs-later-toggle` unfolds them (`toggle_later`, `needs_later_open`) and shows `#needs-later-count` and the next date (`#needs-later-next`).
The line is in the muted ink, as is the icon of a row there, and is not in `needs_count`.
A row there has `-until` in place of `-age`, which says everything that brings the row back, joined with "or" and the date last, and `-now` when one of its conditions is in words.
`need_now` calls `JosephWeb.NeedsComponents.now/2`, which calls `Joseph.Needs.now/2`, and reads the rows again; the row's `-toggle` takes the focus as its heir, or a neighbour's when the group is folded, and the page writes "… is back in Needs you." to `#tasks-action-status`.
The button of each heading names the rows it unfolds in `aria-controls`, and has none while they are folded.
A draft pull request, and one whose checks run, is there with no date: it sorts last, and `#needs-later-next` is left out when no row has a date.
The dashboard follows `Joseph.Needs.subscribe/0`: on `{:needs_changed, messages}` it reads the rows again and redraws the messages of the conversation in use that closed (`show_reaction/3`).
On the phone `joseph:task-filtered` closes the panel and focuses the element named in its `detail.to`, which is how Reply and Show in conversation leave the list.

Checked by hand on 27 December 2026 against a dev server, in Chromium, Firefox and WebKit, at 1440 and 393 pixels, light and dark: axe-core found nothing in `#needs`; the lowest contrast measured from the pixels was 4.56 to 1 (Reply, on the phone in Firefox's dark theme); the focus goes from the group's toggle through each row's toggle, buttons, Reply and link, and on to the first task group; Enter and Space unfold a row and keep the focus; and a row answered elsewhere left as a ghost, with the message's buttons marked.
Rows that leave at once were checked the same day in the three engines, at 1440 and 393 pixels, light and dark: axe-core (Chromium) found nothing in `#tasks-panel` with rows folded, unfolded and gone; the lowest contrast measured from the pixels was 5.14 to 1 (Reply); and the focus went to the next row after an answer by keyboard and after one in another tab, to the row before after the last one, and to `#tasks-heading` after the only one.
Later was checked the same day in Chromium, at 1440 and 393 pixels, light and dark: the lowest contrast measured from the pixels was 5.48 to 1 (what brings a row back, on the desktop in the light theme); Enter on `#needs-later-toggle` unfolds the rows and keeps the focus; and Enter on a row's Now button moved the row into the list and raised the count. The Now button is 44 pixels high on the phone.
The box, the buttons and the answered and unclear rows were looked at on 29 December 2026 in Chromium, at 1440 and 390 pixels, against a dev server with the fake harness and made-up pull requests: a question, a task's question, pull requests with checks passed and failed, an answered row, an unclear one and a paused chain.
At both widths nothing overflowed to the side and every button was at least 32 pixels high; at 390 pixels a typed answer, **Merge it**, **It arrived**, an answer to a task and **End the exchange** each did what they say, and the count went down by one each time.
The trial was in desktop browsers only, so nothing here was seen on a real phone.

### Task motion

What a live change adds to the list grows in and what it takes out shrinks away (the `TaskMotion` hook, `assets/js/task_motion.js`, a thin hook over `ListMotion` in `assets/js/list_motion.js`, tested in Chromium by `assets/test/task_motion_dom.test.mjs`; `run.sh motion` in `dev/screenshots` records it): the hook compares the list with the one it saw last, animates new items with the Web Animations API, and puts a copy of each item that left back where it was (`data-ghost`, inert and `aria-hidden`, its ids removed) to shrink and be removed, so LiveView's own removal is never held back; a card whose `data-group` changed does both.
The server sets `data-motion="on"` on `#tasks` for a live change and for a group opened or closed, and `off` for the first load, another page or a search (`load_tasks/2`); reduced motion moves nothing.
LiveView takes a stream's items out and puts them back on every reset, which drops the focus, so the hook gives it back to the element that had it.
A group opened or closed no longer scrolls the list to its top (`tasks:page`); a new page or a search still does.
A new task reloads the first page and leaves any other as it is, with a line that offers the new ones.

### The task filter and the cards' buttons

A click on a task card filters the conversation to Joseph's messages whose `tasks` holds it (`?task=<id>` in the address, patch navigation; an unknown or archived ID is dropped).
The user's own messages are hidden while filtered, and so are Joseph's reactions on them; new messages about other things are counted on the clear control (`#conversation-filter-clear`), and sending leaves the filter on.
The card's own link to the session page is `#<card id>-session`.
A task that waits for a usage limit to reset (`wait_for` on its row, [sessions.md](sessions.md)) has the line `#<card id>-reset-wait` on its card and `#reset-wait-line` on its page (the `reset_wait` component, with the time in a `<.clock>` so that the browser puts it in its own zone), its chip reads "waiting for a reset" and carries `data-reset-wait`, and the page's `#cancel-reset-wait` ends the wait; `test/joseph_web/live/reset_wait_test.exs` covers both.
A task that said what it waits for (`attention: waiting`) has `#<card id>-wait` on its card and `#task-wait` on its page (the `task_wait` component), and its chip reads "waiting" in the colour of its status.
Below it, a finished task's card has `#<card id>-archive` and an archived one's `#<card id>-unarchive` (`Joseph.Sessions.unarchive/2`, back to the status the last archive left; within the grace period nothing but runtime files is gone, after it what the clean-up removed stays removed; `Joseph.Tasks.unarchive_task/3` wraps it, but no MCP tool calls it yet), and an archived card's `#<card id>-files` says until when its files are kept.
The handler puts the card right itself, pushes `tasks:acted` for the focus (`assets/js/app.js`, with the neighbours noted by `joseph:card-action` at the click), says what it did in `#tasks-action-status`, ignores the opposite button on the same card for `:card_action_bounce_ms` (a second; 0 in tests) and words refusals with `archive_failure/2`.
`Joseph.Sessions`' call sends a message again when the process stopped `:normal` without answering it, as an archived session's does with a call queued behind the archive.

### The phone's header, menu and tasks button

Below the `sm` width the header (`Layouts.app/1`) holds only the menu button (`#nav-menu`), the Joseph icon (`#nav-home`, icon only, `aria-label` "Joseph, back to conversation", `aria-current` on the main page; the menu keeps its Home link too, for completeness and the current-page mark), the server's meters (labels dropped and bars shrunk below 21rem), the widgets button (`#widgets-toggle`, which shows at every width and has no item in the menu), the usage button and the page's own `actions` (the dashboard's tasks button), and the rest is in the menu: `app_menu/1`, a `focus_wrap` drawer (`#app-menu`, a modal dialog) that slides in from the left over a scrim, outside the header's glass.
It links to every page that needs nothing in its address (Home and LiveDashboard as Server status, with items that open the Schedules, Workspaces, Memory, History and Settings overlays; `test/joseph_web/live/app_menu_test.exs` checks this against the router), marks the page passed as `page` to `Layouts.app/1` with `aria-current`, and opens and closes in the browser with `JS` commands (the `AppMenu` hook in `assets/js/app_menu.js` closes it when the window grows to `sm`; the scrims take no touch gestures and `html:has(...[data-open])` stops the page scrolling behind them): the focus goes to its close button and back to the menu button, and Esc runs its `data-close` only while it has `data-open`.
On a phone the button that opens the tasks panel has a dot (`#tasks-state`, `.tasks-dot` in `app.css`) for `Joseph.Tasks.summary/0`: pending (a task needs the user, or is queued or starting), running (pulsing) or done, in the colours of the status chips; the count of what waits for the user (the rows of the Needs you group and the open permission requests) takes its place while there is one, and the button's `aria-label` gives the counts in words.
`ScrollBottom` starts afresh at the end when the list's `data-filter` changes, and on a phone the `joseph:task-filtered` event closes the tasks panel and moves the focus to the conversation.

### Search and the address

The magnifying glass in the list's header searches the tasks (`search=` in the address; the `:search` option of `list_sessions/1`, with `:id` to ask whether one task is in a filtered list): the name, the repository, the branch and a named workspace's name, every word somewhere, in the database, with the waiting tasks filtered too.
The `TaskSearch` hook opens and closes the box in the browser, so it takes the focus inside the tap, and tells the server.
The page, the groups, `search` and `task` are in the address together: `tasks_path/4` makes every link that changes one of them and keeps the others, which `test/joseph_web/live/dashboard_together_test.exs` checks.

## Permission requests on screen

Permission requests on screen: `JosephWeb.PermissionView` (pure) turns a request (`build/1`, which reads the payload's `fields/0`) into rows (`:code`, `:patch`, `:diff`, `:text`, `:prose`, `:path`, `:link`, `:list`, `:meta`), and `JosephWeb.PermissionComponents` draws them (`view/1` prepares a request, `input/1` draws it).
The pages work a request out once, with `JosephWeb.PermissionComponents.views/2`, and keep the result until its payload changes.
The card (`permission/1` in `JosephWeb.JosephComponents`) and the session log (`JosephWeb.PermissionComponents.record/1`) use it, and show the input in full, on the user's own pages: nothing is trimmed or left out, a field no layout reads gets a row of its own, and an empty value is drawn as "empty text", "empty list", "empty object" or `null`. Only a long unchanged run in an edit's diff is folded, never a line with a masking marker in it, and the fold says how many lines it stands for.
A request of more than about 500 lines (`@part`; a line counts once more for each 200 bytes in it) is drawn a part at a time by `JosephWeb.PermissionPartsComponent`, with buttons for the first, previous, next and last part above and below it. Each row then says which of its lines are shown, as "lines 498 to 994 of 1,200", and the gutter's numbers go on from one part to the next. The task's log shows a button in place of such a request and works nothing out until it is pressed. LiveView's test client does not draw a component inside a stream again after an event, so the test of the log's button uses a page of its own (`JosephWeb.PermissionRecordLive` in `test/support`).
The first row of a command, a patch or a relative path is "Directory", from the request's `cwd`, which every harness's hook or plugin sends when it knows the folder. For a Copilot prompt (`screen`) it is "Session directory", because the hook gives the session's folder and an earlier command may have moved the shell to another. A folder changed after the agent asked (`requested_cwd`) has a row of its own under it. The row is left out for an MCP tool, whose server has a folder of its own.
`JosephWeb.VisibleText` cuts the text into lines of pieces, so that a page can show characters that would not be seen or would mislead: controls, direction marks, characters with no width, unusual spaces, runs of eight spaces or more, spaces at a line's end, and a letter of another alphabet inside a Latin word. Joined again, the pieces are the text.
`JosephWeb.PermissionComponents.notice/1`, above the request, says how many such places there are and what their codes mean. It also says when a masking marker such as `[redacted]` is in the text, when a Copilot prompt (`screen`) does not say what it is about (a path prompt's message names the path, so it gets no note), and how sure the page is of an OpenCode command (`whole`, `requested`, `requested_cwd`, `evaluated` and `partial`; see [harnesses.md](harnesses.md)). A `shell` request with none of those comes from a plugin started before it sent them, and its note says that the command may not be whole. These notes are `notes` in what `build/3` returns, at most one to a request, or two when both the command and its folder were changed, and none for most, so that people go on reading them.
Code, files, patches and diffs are drawn by the `exact` rules in `app.css`: monospace, `pre-wrap`, and `unicode-bidi: bidi-override`, so letters stay in their stored order. Long lines wrap, because what is off to the side is easily missed. A new line has its number in the gutter and a wrapped row an arrow. Neither is text, so neither is copied. Values outside such a box (paths, names, labels, list items) have `exact-inline`, which keeps the spaces and the order of the letters in the same way. The agent's description of a command is `:prose` and is drawn as ordinary text.
A browser may break a row after `/` or `-` and shows nothing for a space at a row's end, so `rm -rf /tmp` could be read as `rm -rf / tmp`. In a line over 30 bytes each word with such a sign is therefore an inline block (`exact-word`), which moves to the next row whole and is broken only when it is longer than a row.
The card is a `<dialog>` that the style sheet shows in the page while it is closed. The full-screen view is the same element after `showModal()`, so there is one copy of the command, one pair of answer buttons and one set of ids.
Its hook, `PermissionCard` (`assets/js/permission_card.js`), opens and closes that view, writes the line "↓ 25 more lines below" for the scrolling part, and moves the focus to the request and back to the button. Escape, the close button, a tap beside the card and Android's Back all close the view, and none of them answers. For half a second (`SETTLE_MS`) after a change of view, a change of part, an answer, or a card coming or going, no card on the page takes an answer, so the second tap of a double tap cannot answer the request that has moved under the finger. The time is kept for the whole page in the module, since the card that was tapped may be gone. The buttons have `aria-disabled` for that time, which dims them; `disabled` would take the focus from them. The guard goes by the clock alone, so a press after it counts even if the attribute is still there. A key held down answers once.
On the dashboard the cards are in `.permissions-stack`, which takes half the screen's height at most and shows one whole card with its buttons, and on a phone a card on a task's page is no taller.
`assets/test/permission_card_dom.test.mjs` checks all of this in a browser, at the size of a phone and of a desktop.
The push notification's body, which leaves the server, is `notice/2`, and every word of it is the server's: "It wants to " and the tool's label from `tool_label/1`. The labels are a table in the module (`@labels`) of Claude Code's, Codex's and OpenCode's built-in tools and actions, such as "run a shell command" for Bash and Codex's shell names, "edit a file" and "reach a folder outside its workspace" for OpenCode's `external_directory`; Joseph's own MCP tools (`mcp__joseph__<tool>`, and OpenCode's `joseph_<tool>`) are "use Joseph's <tool> tool", the name matched whole against `Joseph.MCP.Tools.names/1`; anything else is "use a tool". A request with `"screen" => true` (Copilot's) is "It is waiting at a permission prompt.", because Copilot's `tool_name` is a title that Copilot writes. `notice/2` is not given the input at all, so no value, field name, part of an MCP tool's name or title can reach it, and the notifier does no work that grows with the size of the arguments' keys and values (the label lookup still hashes `tool_name`).
Two earlier designs leaked. Masking values missed a secret under a plain name (`value`, `data`), in a command (`echo pw | sudo -S`, `htpasswd -b`), split across Codex's arguments or in prose. Showing field names missed a name that was itself the secret (`connect (hunter2)`), and the same goes for an MCP tool's name or a Copilot title.
The Android outbox keeps a notification's words until the app acknowledges them, so the migration `priv/repo/migrations/20270110090000_app_notices_permission_bodies.exs` rewrites the body of every direct permission notification (tag `permission-…`, not the multi-request `catch-up` one) not yet acknowledged when the server starts. `cut/2` cuts a message from Joseph, masked first, without leaving part of any of the scanner's markers (`Joseph.Secrets.Scanner.markers/0`), and gives `""` for a limit below 1.
`test/joseph/push_test.exs` checks each kind of leak found in review in the notification's body, and sends two requests (an MCP map key and a Copilot title) through `to_browsers/2` and decrypts them; `test/joseph/push/notifier_apps_test.exs` checks the phone's outbox, `test/joseph_web/permission_view_test.exs` the labels and `test/joseph/phone/permission_bodies_migration_test.exs` the rewrite, including that a `catch-up` row keeps its count.
Known layouts: Bash and Codex's shell names (a command that is an argument list is joined; Claude's `timeout` is milliseconds), `apply_patch`, Edit (a line diff by `List.myers_difference/2`, long unchanged runs folded), MultiEdit, TodoWrite, and MCP names `mcp__<server>__<tool>`.
Anything else goes through the generic layout: keys ordered by `@first`, values by shape, nested maps flattened as `filter.labels`, and only what lies deeper than three levels printed as JSON. The label is the key as the agent wrote it, in quotes when it is not a plain name, and a value keeps its type, so `true` and `"true"` look different. An input that is itself a string of JSON is read; a string inside it is shown as it is.
Copilot's `tool_input` is `message`, optional `target` and optional `command`; its `tool_name` is a sentence (`title?`).
OpenCode's `tool_name` is its permission action (such as `shell` or `edit`), and its `tool_input` is the tool's `metadata` with the resources put under a name the layouts know: `command` for `shell` (the whole command, as [harnesses.md](harnesses.md) describes), `url` for `webfetch`, `query` for `websearch`, `pattern` for `grep` and `glob`, and otherwise `path`, or `paths` for several.
The real requests on the live server were all Bash, so other tools' shapes are Claude Code's documented inputs.
`test/joseph_web/permission_view_test.exs` holds the shapes.
Before and after pictures are not part of the repository.

## The confirmation dialog

Nothing in the app asks with the browser's `confirm()`, `alert()` or `prompt()`.
A button that asks first carries Phoenix's `data-confirm`, which holds the question, and may add `data-confirm-detail` (the line under it), `data-confirm-action` (the confirm button's label, "OK" by default), `data-confirm-dismiss` ("Cancel" by default) and `data-confirm-tone="danger"` for something that destroys or stops something.
The root layout renders `JosephComponents.confirm_dialog/1` once, outside LiveView, as `#confirm-dialog`: a native modal `<dialog role="alertdialog">` in a `glass-sheet`, centred on a wide screen and a sheet from the bottom on a phone (`.confirm-dialog` in `app.css`).
`installConfirmDialog/2` in `assets/js/confirm_dialog.js` takes phoenix_html's `phoenix.link.click` event in the window's capture phase, so phoenix_html never calls `window.confirm`, and opens the dialog instead; the confirm button clicks the element again and lets that click through, so a `phx-click` is pushed and a submit button submits its form with its own name and value, as the browser box's OK did.
While it is open, every key and every click stops at the dialog: an overlay under it hears neither the Escape that closes it nor a click away from it.
The danger tone makes the confirm button `glass-btn-destructive` (a solid `--glass-danger` fill with `--glass-danger-ink`) and puts the focus on Cancel; any other tone starts on the confirm button.
Escape, Cancel, a click beside the dialog, a phone's back gesture and the Android app's Back (it is a layer in `viewers.js`) close it, and the focus goes back to the element.
`assets/test/confirm_dialog_dom.test.mjs` runs it against phoenix_html's own script in Chromium.
axe finds no violation in it, but cannot judge contrast on glass; measured from screenshot pixels, its text is at least 7 to 1 in both themes.

## Themes and liquid glass

### Colours, surfaces and the accent

The app follows the device's light or dark setting, with no switch of its own.
The colours are Catppuccin Latte and Mocha, set as the two daisyUI themes in `assets/css/app.css`; the terminal is Mocha in both.
The look is liquid glass: `assets/css/glass.css` (imported after Tailwind, in Tailwind's layers) holds the tokens and the surfaces (`glass`, `glass-bar`, `glass-card`, `glass-solid`, `glass-btn`, `glass-field`, `glass-input`, `glass-strip`, `glass-chip`, `glass-sheet`, `glass-menu`, `glass-smoked`, `glass-warm`), and `@theme inline` in `app.css` makes utilities from the tokens (`text-ink`, `text-ink-muted`, `text-ink-faint`, `bg-well`, `bg-fill`, `bg-solid`, `border-rim`). daisyUI's own `glass` class is excluded.
The accent is lavender: `--glass-accent` is the flat colour (focus rings, links, daisyUI's `primary`), and `glass-accent-fill` (also on `glass-btn-primary` and a chosen reaction) is lit glass in a diagonal gradient from `--glass-accent-from` to `--glass-accent-to`, which less transparency and more contrast make a solid fill (`--glass-accent-image: none`).
The page-load bar in `assets/js/app.js`, the image viewer's focus outlines and the terminal's copy-ready dot on the session page repeat the accent by hand.
Text on glass uses the inks, never `text-base-content/NN`, which falls below 4.5 to 1 on the picture.
The picture is `priv/static/images/backdrop.svg`.
The page header (`Layouts.app`) floats as a rounded bar; in Chromium its rim refracts through an SVG filter that the `GlassRefract` hook (`assets/js/glass.js`) draws and names in the bar's own `--glass-lens`.

### Lists under floating bars: the underlay and the frost

On the dashboard the conversation and the tasks scroll the whole height of the page under what floats over them (`.under`, `.under-top`, `.under-scroll`, `.under-bottom` in `app.css`): the `Underlay` hook (`assets/js/underlay.js`) writes each floating stack's height on the list beside it, as `--under-top` and `--under-bottom`, and sends `joseph:underlay`, which `ScrollBottom` takes to stay at the end.
The requests for a decision (`#permissions`) name the elements that take their height in `data-underlay-for`.
Every hook on the page is read in one go and then written in one go (a microtask, and one `ResizeObserver` for all of them), and a value is written only when it differs from what is there.
Each blurred surface costs the browser a pass over what is behind it, so messages and the cards in the phone's task sheet are `glass-solid`, with no blur.
Behind each floating stack is one sheet of frost (`.under-top::before`, `.under-bottom::before`) that runs from the edge of the screen to the far edge of the last bar, with no fade, so the gaps between the bars are blurred too and the open part of the list between the stacks never is.
Where it meets the open part a mask gives it the outline of the edge bar (the last bar of an upper stack, the first of a lower one), rounded corners and all, with no blur beside that bar; the `Underlay` hook writes the bar's height and radius on the stack as `<property>-edge` and `<property>-radius`, and until it has the sheet is a plain rectangle.

### What a change of size may cost

A long conversation has some twenty thousand elements, and three things made the browser work out the style of all of them again for one small change; each cost Chromium 100 to 160 ms and WebKit 250 to 420 ms with 900 messages.
Keep them out of the dashboard:

- A custom property written on `<html>`, or on any ancestor of `#messages`. A custom property is inherited, so every element below takes the change. Write it on the element that uses it, have LiveView leave that element's `style` alone (`this.js().ignoreAttributes(el, ["style"])` in a hook, `liveSocket.js()` elsewhere), and register it in `app.css` with `@property` and `inherits: false` when the element has the messages inside it. `syntax: "*"` with no initial value keeps `var()`'s fallback working. `Underlay`, `GlassRefract`, `watchViewport`, `TopicPicker` and `UsagePanel` all write this way. A pseudo-element does not see a property that is not inherited, and WebKit does not follow a change through `inherit`, so hand such a value on in a second, plain property (`--_offset` on `.under-top`).
- A property of the list's own that holds a sum of those (`--_x: calc(var(--under-top) + …)` on `.under-scroll`): it is inherited too.
- A `:has()` on an ancestor of `#messages` or `#tasks-scroll`. Put the state on the element the rule styles, as an attribute (`data-float-way` on the list).
- A rule that names every descendant of an element by an attribute, as daisyUI's button did (`[class~="not-prose"] *`): Chromium then works out everything inside an element again whenever that attribute changes on it, and for `class` that is every class LiveView or a hook toggles. `app.css` leaves daisyUI's `button` out for this, and `CoreComponents.button/1` draws a `glass-btn`. Check a new daisyUI release for the same before taking it.

The `ScrollBottom` hook's `show()` writes the jump button only when what it shows has changed, since it runs for every scroll event.
`assets/test/busy_line_dom.test.mjs` checks where the sizes are written and that an unchanged size writes nothing.

The pages' socket is compressed (`compress: true` on `/live` in `JosephWeb.Endpoint`, checked over a real socket in `test/joseph_web/live_socket_compression_test.exs`): the reply to a page's join is all of its HTML again, 1.5 MB for 900 messages and 190 KB on the wire.

### The Working line and the countdown

The "Working" line (`#coordinator-busy`, `data-underlay-float`, `.under-float`) floats just above the lower stack on its own small blur, out of the sheet; the list is padded for it.
It is drawn whenever Joseph runs, with `data-shown` saying whether it shows, and fades in and out in CSS; the hook writes its room apart as `<property>-float` (none while `data-shown="false"`), and the list's padding slides to it through the registered property `--under-float-room`, with the messages' timings (`--motion-*` in `app.css`, the same as `ENTER_MS`, `LEAVE_MS` and their easings in `list_motion.js`; `assets/test/motion_tokens.test.mjs` checks they agree).
`ScrollBottom` follows the list's own running transitions as well as its items', so a list at its end stays there while the room slides.
The slide out has its own timing, which `app.css` picks by the list's `data-float-way` (`in` or `out`); the `Underlay` hook writes it with the room, by whether the room grew or shrank. A float that a new message takes the place of (`data-gave-way`) gives its room back with the entering timing, the same as the message growing in; with the two timings mixed, the end of the list rose 15 px and sank again.

The countdown before the assistant gesture's words are sent (`#message-assist`, `assist_countdown/1`, [dictation.md](dictation.md)) is a second float in the same stack, with the same class, room and transitions, and its own `data-shown`, which the `Dictation` hook writes.
It has `data-underlay-float="wide"`: it is as wide as the stack, so nothing fits beside it, and what comes before it in the stack is lifted over it (`lifts` in `underlay.js`, handed to `app.css` as `--under-float-lift`). So the Working line stands above the countdown when both show, and the button to the end of the list (`data-underlay-lift`) above that, while the countdown itself never moves under a finger.
Being in the stack and not in the list, it is in view wherever the list is scrolled to; a reader who has scrolled back stays where they were.
It has the solid fill `--glass-solid-firm` and no blur of its own, since its words must be read in three seconds and WebKit pays for each blur.
Nothing slides for two frames after a stack is first measured (`data-underlay-settling` on the lists and their lower stacks) or with reduced motion.
`assets/test/busy_line_dom.test.mjs` and `countdown_dom.test.mjs` check them in a browser with the real `app.css` (Chromium, or WebKit with `DOM_TEST_BROWSER=webkit`).

### Scrims, the task sheet and safe areas

The scrim behind the phone's task sheet (`.glass-scrim`) blurs and does not darken; a modal `dialog.glass-sheet` keeps a light dimming, and with less transparency or more contrast, where nothing blurs, both dim.
The phone's task sheet has no panel of its own: its glass is taken off at every width (`#tasks-panel.glass` in `app.css`), so the cards lie on the scrim's blur, and only with less transparency, more contrast or no `backdrop-filter`, where the scrim does not blur, does it keep a solid fill.
The sheet only blurs, with no tint or saturation, so it leaves an empty backdrop as it was; the bars in a stack carry the tint and do not blur again.
The bars and the frost blur lightly (`--glass-blur-bar`) and the bars have a clearer tint (`--glass-tint-bar`), so text that scrolls under shows as soft lines.
That tint was checked at 4.5 to 1 for ink and muted ink against a user's message in the accent, and a bar draws faint ink as muted.
The page runs under an iPhone's status bar (`viewport-fit=cover`, `black-translucent`) and under the Android app's bars, and keeps clear of them with `env(safe-area-inset-*)`.

## The on-screen keyboard

The on-screen keyboard: an iPhone draws it over the page and neither `dvh` nor the viewport meta tag follows it, so `assets/js/viewport.js` (`watchViewport`) measures what is left.
While a keyboard is open it puts the class `keyboard-open` on `<html>`, and `--viewport-height`, `--keyboard-inset` and `--viewport-offset-top` on the page (`#app`) and its header, and `assets/css/app.css` uses them: a page that fills the screen (`.app-fill`, the dashboard) takes that height and is scrolled back to the top, and any other page keeps scrolling, with its header on the visible part and the field in focus brought above the keyboard.
The keyboard is open when a field that takes typing has the focus and the visual viewport is more than 120px shorter than the full height, which is the largest of `window.innerHeight`, the root's `clientHeight` and, on a touch screen, the tallest visual viewport seen at that width.
Events arrive late or not at all on an iPhone, so the script looks again for a second or so after each change of focus.
The decision is the pure function `step/2`, tested in `assets/test/viewport.test.mjs` with the numbers each browser gives; `mix test` runs those through `test/joseph_web/assets_test.exs` when node is installed.
An overlay's sheet (`.widgets-panel`) is fixed at the end of `<body>`, outside `#app`, so while one is open the script writes the three on it too, with a fourth, `--keyboard-bottom` (`sheetBottom/3`: how far above the bottom of the layout viewport the visible part ends). On a phone the sheet's bottom edge goes there and it is no taller than the visible part; on a wide screen it follows the visible part down. A field in a sheet is brought into view by scrolling the sheet's body (`scrollIntoView` with `block: "nearest"`), never the page behind it.
The terminal's touch keys (`[data-terminal-keys]`) are given the same four values, and for the terminal's field it is the bottom of the whole box (`[data-terminal]`), the keys included, that is brought above the keyboard ([terminal.md](terminal.md)).
None of it has a test on a real iPhone, so check there after changing it.

## The screen wake lock

The drop zone's overlay (`.attach-drop` in `app.css`) shows while the zone has the class `attach-drop-over`, which `installDropZone` in `assets/js/drop_zone.js` (called once from `app.js`) sets from `dragover` events that carry files, over the zone or any child of it. LiveView's own `phx-drop-target-active` counts `dragenter` and `dragleave` and was left on when a drag left the window, so the overlay does not use it. The class comes off when a `dragleave` has no `relatedTarget`, on drop, dragend, Escape and window blur, and when no `dragover` has come for half a second. `assets/test/drop_zone_dom.test.mjs` tests it in Chromium and WebKit.

The screen wake lock: `assets/js/wake_lock.js` keeps the screen on with the Screen Wake Lock API while the page is visible and there is a reason to.
There are named reasons, and the lock is held while any stands: the setting (off by default, switched on for each device), `DICTATION`, `READ_ALOUD` and `QUICK_ANSWER`.
A reason other than the setting is taken with `hold(name)`, which answers the function that gives it back; `screenReason(name)` makes an on and off switch of that, one for each holder, so that two of a name are given back one at a time.
The lock goes a microtask after the last reason, so that one reason following another keeps it.
The `Dictation` hook holds `DICTATION` from `setState` while it is `listening` or `transcribing`, which every way of starting and ending a dictation goes through (the microphone, held or tapped, a held key, the app's buttons), and gives it back when it is destroyed.
`read_aloud.js` holds `READ_ALOUD` while the speaker has something being read (`onSpeaking`), in the app and in a browser alike.
`assist.js` holds `QUICK_ANSWER` from the question to the server's reply and, when the answer is read aloud, until the reading has ended, or for `ANSWER_READ_MS` at the longest. That reading is not the speaker's, so `onSpeaking` does not see it.
The choice is `joseph:keep-screen-on` in `localStorage` (`"1"`, or absent), like the push-to-talk key, and a `storage` event carries it to other tabs.
`app.js` calls `pageAwake()`, so every page has one controller (`keepAwake`), and the settings section `#screen` (the `KeepScreenOnSetting` hook, `phx-update="ignore"`: the checkbox `#keep-screen-on` and the line `#keep-screen-on-state`) uses the same one.
The lock is released on `visibilitychange` to hidden and on `pagehide`, and asked for again when the page shows.
A refusal, or a release by the browser while the page is visible, is said in the line under the checkbox (only with the setting on) and not retried until the page is next shown, the box is ticked again or another reason is taken.
The Android app has no code of its own for this: its WebView is left to answer the request.
`assets/test/wake_lock.test.mjs` tests it, and `assets/test/wake_lock_dictation_dom.test.mjs` tests it with the `Dictation` hook in Chromium and `read_aloud_dom.test.mjs` with reading aloud, and `quick_dom.test.mjs` with a quick answer.
