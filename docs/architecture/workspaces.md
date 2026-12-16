# Workspaces and git

Scratch areas and worktrees, archive clean-up, how a repo task ends, git modes and lanes, the workspaces overlay with the overlay shell the other header overlays share, and project icons.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## Workspaces: `Joseph.Workspaces`

### Repositories and worktrees

`Joseph.Workspaces`: `scratch` areas and `repo` worktrees.
Repositories are listed by name under `config :joseph, :repos` (`JOSEPH_REPOS=name=path:name=path`), and a `repo` workspace is a git worktree of one at `<workspaces>/<repo>/worktrees/<branch>-<id>` (`Workspaces.worktrees_dir/1`), on its own branch.
Worktrees made before that layout are at `<workspaces>/<repo>/<branch>-<id>`, and every code path (reuse, release, sweep, `worktree_branch/2`, `unsaved/1`, `pull_request/1`) uses the row's stored `path` and never rebuilds it, so both layouts work side by side.

### Archive clean-up

Archiving a task stops its agent and removes the harness's runtime files at once, and keeps the rest for a grace period: `Joseph.Sessions.Cleanup` removes a session's workspace or private directory `Joseph.Preferences.archive_days/0` days after `archived_at` (preference `archive.keep_days`, 7 by default, 0 to 365, in the settings overlay; `config :joseph, :archive, keep_days:` when none is chosen), and fails safe: nothing is deleted except on a check made just before the delete, under a `:global` lock of the session's own and its workspace's lock (`Workspaces.lock/2`), which `Sessions.archive/2` and `Sessions.unarchive/2` take too (`Cleanup.holding/2`, waiting for a removal under way).
The check passes only while the session is still archived with the `archived_at` the removal is for (`clean_up/3` takes it, and the retries carry it), its files are not marked gone, and its grace period is over at that moment as the setting stands then, or the disk holding its files is short of space on a `df` read under the locks.
Only then does it set `cleaned_up_at`, and a removal that only the low disk allowed and that could not finish (work not committed, another task in the workspace) clears it again, so no later sweep finishes it on a disk with room; a retry checks everything again, so a grace period made longer gives the files back too.
A removal that cannot get the session's lock in a few tries (`:lock_tries`) leaves the files for the next sweep.
It sets `files_removed_at` and writes `files_removed` together, in one transaction of the session server (`Sessions.files_removed/3`, which marks only the archive it names), only once the files are gone, logging the removal only where something was removed; until then every sweep tries again, quietly after the first `workspace_kept` or `files_kept` event.
An archive runs `Cleanup.on_archive/1` in its transaction: a new grace period, unless the files are gone already, as they are when the scratch area or worktree was removed while the task was not archived, or when a task with no workspace of its own has no private directory left (`removal_due/1` is then `nil`).
With 0 days it runs straight after `Sessions.archive/2`, under `Joseph.Sessions.CleanupSupervisor` (`clean_up: :inline` in tests, which also set `keep_days: 0` so older tests see removal at archive).

### Locks, reuse and relabelled worktrees

`Workspaces.release/1` counts a session as using its workspace while it is not archived or has no `cleaned_up_at`, so a shared workspace goes with the last session and a new task on a kept worktree's branch works in that worktree.
`release/1`, `occupy/2` (which `Joseph.Tasks` creates a task in, trying again on `{:error, :workspace_removed}` or `{:error, :workspace_changed}`: it refuses a row whose type or branch is not the copy's, and marks removed, pruning git's record, a scratch area or worktree whose directory went without the row saying so, unless git still holds the worktree after the prune, as it does a locked one: `{:error, {:worktree_held, path, branch}}`, and the row stays) and `promote/2` (which takes it before the vault's lock) hold a `:global` lock of the workspace's own and read its row again under it.
A session keeps the task branch it asked for in `branch` (`Workspaces.task_branch/1`), and in a task branch's worktree `active_session/1`, which a request joins, counts only a session that asked for the branch the row names now.
A kept worktree whose checkout moved to another branch is relabelled, under its lock, with that branch and not reused, unless that branch is none or the default branch (`{:error, {:worktree_default, ...}}`); a request on the branch lane never gets the default branch, kept worktree or new, nor the direct lane's workspace, and the default branch is known from the checkout or the remote even when the fetch does not bring it (a clone of one other branch).
Before a queued task's agent starts, and before an agent that has gone is resumed, `worktree_branch/2` checks that its worktree is there with the session's `branch` checked out.
A worktree with uncommitted work is kept (the sweep tries again later) and the branch always stays.

### Low disk and the sweeper

The sweep also cleans up early, oldest archive first, the archives on a disk (the workspaces' or the scratch areas') that has less than `low_disk_percent` (10) free, by `df -Pk` (`:df` and `:df_timeout` in the `:archive` config; a reply it cannot read, or none in time, is logged and counts as room enough), whose line `parse_df/1` reads from the numbers since names can hold spaces.
It measures each archive's disk before trying it and once more under the locks, and stops on a disk once it has room.
While early removal is on (`Cleanup.early?/0`), an archived card says its files are kept until a date unless disk space runs low.
`Joseph.Workspaces.Sweeper` runs both sweeps hourly and also removes scratch areas after their `ttl`, which waits for any grace period.
Claude Code asks about trust for the repository a worktree belongs to, not the worktree, so the adapter marks the listed repository as trusted.

## How a repo task ends

How a repo task ends: `workspaces.repo_finish` in the policy (`pull-request` by default, `push` or `none`) puts the rule in the worker's instructions (`Joseph.Harness`) and Joseph's (`Joseph.Coordinator`): commit on the task's branch, push it, open a pull request, and do not merge into the default branch or push to it.
`Joseph.Tasks.complete_task/2` checks the worktree with `Joseph.Workspaces.unsaved/1` and refuses with `{:error, {:work_not_saved, details}}` and a `completion_refused` event while it holds changes that are not committed or commits on no remote and no other local branch.
The task completes all the same with `unpushed_reason`, with no remote, or under `none`, and the report then has `work_at_risk`.
A session's `pr_url` comes from `complete_task`, or from `gh pr view` (`Joseph.Workspaces.pull_request/1`; `config :joseph, :gh`, `false` in tests), is written with a `pr_recorded` event (never once the session has closed: `{:error, {:closed, status}}`, as `complete_task` gives a repeat that comes after the task was archived), and is shown by the `pr_link` component on the dashboard and the session page.

## Git modes and lanes

### The two lanes

Git modes: a `repo` workspace is on the branch lane (a worktree on a task branch, as above; a new branch is cut from the remote's default branch after a fetch) or the direct lane (`lane: "direct"` on the workspace row: the default branch, in the listed checkout itself, whose path the row stores, one for each repository, never removed).
A repository's mode is `branch`, `direct` or `mixed`, set with it in `config :joseph, :repos` (a path, or a map with `:path` and `:mode`; `JOSEPH_REPO_MODES=name=mode:name=mode`, `services.joseph.repos.<name>.mode`), and failing that the policy's `workspaces.git_mode`, which is `mixed` by default.
`Workspaces.create/2` enforces the mode: `start_task` takes `workspace.lane`, and a lane the mode closes is refused with nothing started.
Before an agent starts on the direct lane, the session server runs `Workspaces.prepare/1` in a process of its own while the session stays `starting`, on the listed checkout with its own remote (`Git.remote/1`, whatever it is called; none is `{:no_remote, repo}`): on the default branch (`off_branch`), nothing uncommitted (`uncommitted`), fetch, no commit the remote lacks (`unpushed`), fast-forward, in that order.
A checkout that fails a check is never touched; the session fails with a `workspace_not_ready` event and the reason goes upstream (`Workspaces.explain/1` has the words).
A direct row from before, at the clone the server used to keep at `<workspaces>/<repo>/direct`, is pointed at the listed checkout first (`Workspaces.repoint_direct/2`, under the workspace's lock, with a `workspace_moved` event) when that clone is clean, on the default branch and level with its remote, or gone, and otherwise refused with `direct_checkout` for the clone's path; the folder is never deleted.
Workers' and Joseph's instructions follow the lane (the worker is told the remote's name, `Workspaces.remote_name/1`), and `complete_task` checks the checkout and records no pull request.
On the direct lane `Workspaces.unsaved/1` counts the commits on `HEAD` and the default branch that the remote's default branch lacks (`Git.lacking/4`), not `Git.unsaved/2`'s "on no other local branch", since the listed checkout holds every task branch.
Nothing is caught up after a completion any more; old logs may hold `checkout_caught_up` events.

### The move to the `worktrees/` layout

`Joseph.Workspaces.Layout` is the one-off move to the `worktrees/` layout, run by hand with the service stopped through `joseph-release eval` with the service's environment (its moduledoc and `docs/upgrading.md` say how).
`joseph rpc` cannot reach the installed service, which is not a node (`RELEASE_DISTRIBUTION=none`), and the workspace locks are held in the virtual machine that runs the move, so it must never run in a second copy of the release while the server is up; only `pending/0` may run beside the server.
`pending/0` changes nothing, `relocate/0` takes each flat branch-lane row's lock, skips it while any session that uses it is not closed (`:in_use`), when its directory is gone (`:missing`), when the target exists (`:target_exists`) or when `git worktree move` refuses (`{:git, output}`, as for a locked worktree), otherwise moves it (`Git.move_worktree/3`), updates the row and writes `workspace_moved`; a row whose directory went while `worktrees/<name>` is on git's list is put right (`recovered: true`), so it is safe to run again; and it repoints old direct rows with `idle_only: true`.
It answers `%{moved:, skipped:, direct:}` with each `from` and `to`.

### Time limits on git, and `list_repos`

The workspaces overlay shows the direct lane on the repository's own entry (`:repo` with `lane`, `branch` and its tasks), so the directory is listed and measured once; only a direct row still at an old clone is a `:clone` entry.
`list_repos` gives Joseph the modes.
Every git command has a time limit, run by `Joseph.Command.run/3`: those that talk to a remote (`fetch`, `clone`, `ls-remote`, `push`, `pull`) give up after `config :joseph, :git_timeout` (a minute), and local ones, which can take long on a big tree, after `:git_local_timeout` (ten minutes), so that only a hang ends them.
`gh pr view` gives up after `:gh_timeout`.
`Joseph.Command.run/3` runs the program under GNU `timeout` and sends `KILL` to its process group afterwards, so a grandchild that ignores `TERM` goes too; one that left the group with `setsid` does not.
The wait for the output ends as well, at the limit plus `--kill-after` and a second, even when something outside the group still holds the pipe: a daemon the program started, or a stopped tmux server holding a client's (the tmux client passes its stdout to the server).
Without a GNU `timeout` it only stops waiting.

## The workspaces overlay, and the shared overlay shell

Workspaces overlay: `JosephWeb.WorkspacesComponent`, the header button `#workspaces-toggle` (right after `#widgets-toggle`, from the `sm` width up; the phone's menu has `#menu-workspaces`, which pushes `open` to `#workspaces-menu`) and a read-only overlay in a portal (`#workspaces-portal`, `#workspaces-panel`).
Its button and shell are `JosephWeb.OverlayComponents.overlay/1`, shared with the history, memory, schedules and settings overlays (rows are `.overlay-row`, header toggles `.overlay-chip`; `JosephWeb.OverlayHelpers` in `test/support` looks inside a portal): the root `div` a LiveComponent needs takes `root_attrs/2` (Esc while open), and the shell draws the button (`open` or `close` for the state it was drawn in, never a toggle), the scrim, the panel with its fixed header and the scrolling body, every id `<name>-<part>`, with the widgets overlay's classes (`widgets-panel`, `widgets-head`, `widgets-body`, `widgets-scrim`) and its open and close rules; the `OverlayPanel` hook in `assets/js/overlay.js` moves the focus to `data-title` and back to what had it when the overlay opened, or else the button, or else `#nav-menu` when the button is hidden.
LiveViewTest cannot look inside a portal, so the tests render `#<name>-portal`, unwrap its `<template>` and send events with `with_target(view, "#<name>-menu")`.

What the shell gives an overlay that has more than a list:

- A detail view (one memory out of the list, say): the component passes `back`, the back button's label, while it shows one. The header then has `#<name>-back` in place of the icon, which sends `back`, and `root_attrs/3` given the same label makes Esc send `back` as well. Both send the label as `from`, and the component ignores a `back` from a step it has already left: on a touch screen with a keyboard, Esc also presses the button through the `CloseWatcher`, so one press arrives twice. The `OverlayBack` hook on that button (`assets/js/overlay.js`) puts the detail view on the stack in `assets/js/viewers.js` above the overlay's own layer, a microtask after it is drawn so that it is on top even when both arrive in one update, so the Android app's Back and a phone browser's back gesture (through a `CloseWatcher`) go from the detail view to the list and only then close the overlay. It focuses the overlay's title when the detail view opens and, when it goes, the row given as `back_focus` (`data-return`). The overlays do not write their state to the address, so a desktop browser's Back button still leaves the page. `assets/test/overlay_back.test.mjs` covers the order.
- A status line: `status`, `{:info | :error, text}` or nil, set with `OverlayComponents.say/3`, drawn as `#<name>-status` (`role="status"`) in the fixed header. A component's flash never reaches the page. An overlay that leaves `status` out has no line.
- Live changes: a component cannot subscribe to anything, so its `on_mount/4` calls `JosephWeb.OverlayFeed.attach/3` with a topic and a `match` function. The page subscribes, and the messages `match` picks out reach the component as `changed:`, a list, in one `send_update` per burst (150 ms; `flush_ms: 0` under `config :joseph, :overlay_feed` in tests hands each on at once). The component ignores them while closed and keeps what is being typed. The settings overlay's phone state comes this way.
- The keyboard: an open sheet gets the keyboard's measurements from `assets/js/viewport.js` (see [web-ui.md](web-ui.md)), so its inputs stay above an iPhone's keyboard.
- A retired page's address: `JosephWeb.RetiredPageController` has an action for each page that became an overlay (`/usage`, `/settings`, `/history`), and `overlay_path/3` builds the dashboard's address with the overlay open and the old parameters kept or renamed. The overlay's `on_mount/4` reads them.

### The list and the sizes

`Joseph.Workspaces.Overview.list/0` gives the top-level entries: the listed repositories (`repo`, with `mode` and `default_lane`), whose `children` are their `worktree` (branch lane) and `clone` rows (only a direct-lane row still at an old clone; one at the listed checkout is folded into its `repo` entry), newest `active_at` first; each `named` workspace; one `scratch_areas` group (id `scratch-areas`, no `path`) whose children are the `scratch` and `none` rows (the newest session's private folder, only while it exists); and a worktree or clone of a repository no longer listed.
Each has its newest session and the count.
`active_at` is the latest `updated_at` of the workspace's sessions, or the row's `inserted_at` when it has none.
The list reads the policy's git mode once (`Workspaces.repo_mode/1` parses AGENTS.md on every call, which once took most of the list's time).
The overlay reads the list with `start_async/3` (a test can hold it back with `list:` under `config :joseph, :workspace_sizes`), shows a group's children behind a disclosure button (`#workspace-<id>-toggle`, `expand` event, state in `expanded` until it closes), ten to a page with Previous and Next (`page` event, `pages`, `#workspace-<id>-pager`, `-previous`, `-next` with `aria-disabled` at the ends, `-range`), dims those whose task is archived (`data-archived`), and measures only the folders on show: the top-level rows' own, and the page on show of each open group.
The `on_mount` hook gathers `{:workspace_size, ...}` messages in the page's process dictionary and hands them over in one `send_update` every `:flush` ms (250), because a full redraw for each of 376 figures held the page for over five seconds; `test/joseph_web/live/workspaces_scale_test.exs` guards this with 360 rows.
A parent's size is `Overview.total/2`, the sum of the figures there are, and sorting by size uses it.
`Joseph.Workspaces.Sizes` is a GenServer with an ETS cache of `du -s -k -x -P` figures by path (`:max_age`, `:timeout`, `:max_jobs` under `config :joseph, :workspace_sizes`; `:server` names another server for tests), measuring in monitored processes whose exit reason carries the result, broadcasting `{:workspace_size, path, size}`; the component subscribes only while open.
`?workspaces=1` opens it.

### The rows

Each row (`.workspaces-row`, `glass-solid`, or `.workspaces-row-archived` with `data-archived`) is a grid of two lines: a worktree's row is 56 pixels high on a desktop and 82 on a phone. The first line has the kind's icon, the name (`-name`, with the path as its title), the kind's chip (`-type`), the git facts (`-git`), the size on the right (`-size`) and the VS Code button (`-code`, which spans both lines). The second (`.workspaces-meta`) has the disclosure button (`-toggle`), a repository's sizes in parts (`-sizes`), the task (`-task`, `-task-link`) and the path (`-path`), and wraps when it runs out of room. From the `sm` width the git facts follow the name; below it they take a line as wide as the row (`grid-template-areas`).
Under its repository a child leaves out what its parent's row already says: the kind of a `worktree` (or of a `scratch` row in the scratch group) goes to screen readers only (`-type` with `sr-only`), `nested_git_line/1` drops the branch lane, which every `worktree` is on (a `clone`'s direct lane stays), and the word "Task" before the link is for screen readers only. `parts_line/2` leaves out the worktrees' count, which the disclosure button just before it gives.
The task's name is cut short with an ellipsis, with the whole name in its title, and the path takes what is left of the line, or a line of its own when less than 10rem is left. The path is cut at its start, so that the folder's own name stays in view: its box is `direction: rtl` and the path inside it a `dir="ltr"` span.
`JosephWeb.JosephComponents.code_link/1` with `icon_only` draws the VS Code link as a round button with a pencil (a worktree's own icon is the code brackets), titled "Open in VS Code", whose words for screen readers name the workspace ("Open pricing-page in VS Code"). It comes after the task in the DOM, so the focus goes through a row as it reads: the disclosure button, the task, then VS Code.
On a coarse pointer the VS Code button, the disclosure button and the pager's buttons are 44 pixels, and the task link 24.

Checked by hand in Chromium on 15 December 2026, at 1280 and 390 pixels wide in both themes, with the website's 23 worktrees open: axe-core finds nothing in the rows (its one finding, `landmark-no-duplicate-banner`, is the shell's `<header>`, and it cannot judge contrast on glass); contrast measured from the screenshot's pixels, with the text made transparent, is at least 4.65 to 1 for every text in the rows, the path included, which is muted because faint fell to 3.7; and the Tab order is the one above.

## Project icons: `Joseph.Workspaces.Icons`

An icon belongs to a project, `{kind, name}`: `{"repo", name}` for a listed repository and `{"named", name}` for a named workspace, its `vault_path` less `workspaces/`. `Icons.key/1` gives a workspace row's project, so every worktree and the direct lane's row show the repository's icon, and a scratch area or `none` workspace has none.
The table is `workspace_icons` (`Joseph.Workspaces.Icon`), unique by kind and name, with the picture's bytes in `data`. It is a table and not files in the vault because a page reads every icon's version in one query (`Icons.versions/0`, which leaves out the bytes) and serving one reads no file, so there is no `Joseph.VerifiedFile` helper per icon, and because a repository has no row of its own to hang one on.
`source` is `detected`, `chosen` or `cleared`. A `cleared` row has no type or data. `Icons.detect/4` leaves any row alone unless given `force: true`, so neither the backfill nor a new named workspace replaces a choice or brings back a cleared icon.
Every change goes through one upsert, which broadcasts `{:workspace_icon, kind, name}` on `Icons.subscribe/0`'s topic.

`Joseph.Workspaces.IconImage.check/1` is the one gate, for found and chosen pictures alike. Rasters go through `Joseph.Widgets.Images.sniff/1` and `frames/4`. From an ICO the largest picture is kept if it is a PNG; otherwise the ICO is kept whole as `image/x-icon`, after its directory, offsets and each picture's header have been checked. An SVG is refused, never cleaned: no script, `foreignObject`, `iframe`, `embed`, `object`, `a`, `set`, no animation of `href`, no `on*=` attribute, no `javascript:` or `vbscript:`, no DOCTYPE, entity or style sheet instruction, no `@import`, and every `href` and `url()` must point into the file or at a `data:` PNG, JPEG, GIF or WebP. The limits are 512 KB and 2048 pixels a side.

`Joseph.Workspaces.IconFinder.find/1` looks in a fixed list of web roots and their `images`, `icons` and `img` folders for favicon names, and reads the icons named by manifests and by the `<link rel="icon">` of `index.html` and `app.html` (with SvelteKit's `%sveltekit.assets%` taken out). An address starting `/` is tried in each web root and the first regular file wins. It reads at most 40 files, each through `Joseph.VerifiedFile` with a 5 s limit, so a link is never followed, and refuses any path with `..`. It takes an SVG first, then the largest shorter side, then the earliest found. On 15 December 2026 it found an icon in all 11 repositories on the development host: SVGs in eight, a PNG from a manifest in `wheel`, the largest `favicon-228.png` in `ecs`, and the PNG inside `askme`'s `favicon.ico`.

The backfill is `Joseph.Workspaces.IconBackfill`: once ten seconds after the start, then every `:backfill` milliseconds under `config :joseph, :workspace_icons` (an hour; `nil` turns it off, as `config/test.exs` does). `Icons.detect_later/2` looks at a named workspace when `Workspaces.create/2` makes it or `promote/2` moves a scratch area into the vault: in a task under the icons' `Task.Supervisor` (started in `Joseph.Application`), or with `detect: :inline` in a test that wants it, or not at all with `detect: false`, the tests' default.

`JosephWeb.WorkspaceIconController` serves `/workspace-icons/<kind>/<name>` (the name in as many parts as it has) in the `:browser_media` pipeline behind `:require_device`, with the widget pictures' headers: `nosniff`, `cross-origin-resource-policy: same-origin`, `private, no-cache` and the SHA-256 as the ETag, answered 304. Its CSP lets an SVG opened as a page use its own inline styles and `data:` pictures and nothing else, sandboxed. `Icons.url/3` adds `?v=` with the start of the SHA-256.

`JosephWeb.JosephComponents.workspace_icon/1` draws an `<img alt="">` with the `.workspace-icon` class (`object-fit: contain`, slightly rounded) when there is a `src`, and otherwise a span with the `fallback` hero class, both with the given `id`. The places:

- The task card: `#task-<id>-icon`, in place of the speech bubbles; the funnel of a filtered card stays. `DashboardLive` puts `icon` on each card from one `Icons.versions/0` read and reloads the cards on a change.
- The task page: `#session-icon` before the name in the `h1`, only when there is an icon, and `#workspace-icon` in place of the folder on the `#workspace` line. `SessionLive` subscribes and reassigns.
- The workspaces overlay: `#workspace-<id>-icon` in the row's tile, at `size-5` on a clear tile (`.workspaces-icon-own`) for an icon and as before for the kind's icon. `Overview.list/0` puts `icon` on `repo` and `named` entries.

Joseph's tools are `set_workspace_icon` (`workspace`, optional `kind`, and one of `image`, a files-area address read by `Images.read_source/4`, `attachment`, an id checked by `Joseph.Attachments.fetch_for/2`, or `detect: true`) and `clear_workspace_icon`, in `Joseph.MCP.WorkspaceIconTools`.
The tests are `test/joseph/workspaces/icon_image_test.exs`, `icon_finder_test.exs` and `icons_test.exs` (which covers the tools), `test/joseph_web/controllers/workspace_icon_controller_test.exs` and `test/joseph_web/live/workspace_icons_test.exs`.
