# Files, the vault and memory

A task's files area with its viewers, the vault and its atomic writes, and Joseph's memory.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## Files areas: `Joseph.Files`

### Opening a file safely

`Joseph.Files`: a files area for each task, apart from its workspace, where the agent puts what the user should open (`JOSEPH_FILES_DIR`, with its address in `JOSEPH_FILES_URL`).
`JosephWeb.FilesController` serves it at `/files/<session id>/` to logged-in browsers, sandboxed.
Both it and `JosephWeb.DocumentController` go through `Files.open/2` (its checks of the open handle are `Joseph.VerifiedFile`'s, which the widgets' vault files use too; on Linux the runtime never opens the path itself, since Erlang cannot open without waiting and an open that waits on a FIFO holds one of its few I/O threads for good: a helper `sh` under GNU `timeout`, one of those `Joseph.VerifiedFile.Opener` keeps running, opens it on descriptor 3, and only when `/proc/<helper>/fd/3` is a regular file does the runtime open it there; a helper whose open waits is given up after `:open_timeout` and killed (never once its exit status has come: `Opener.kill/1`), nothing is ever opened for writing, and `Files.read_file/4` and `VerifiedFile.read_whole/4` read in a process of their own with a time limit; `test/joseph/verified_file_test.exs` renames FIFOs away while more opens wait than the runtime has I/O threads), which takes a session ID only as the server writes it (`Files.session_id/1`: lower-case 8-4-4-4-12 hex, since `Ecto.UUID.cast/1` takes any 16 bytes, `../../../../tmp/` among them), refuses `..`, every link on the way (the session's folder included) and a file with more than one name (a hard link, which `list/1` leaves out too), then opens the file and checks the open handle: where `/proc/self/fd` says it is (or, with no `/proc`, the path looked at again) and its type.
The controllers read only from that handle (`Files.read/2`, never more than the limit and a byte; `Files.pread/3`, streamed with the `content-length` of the file as opened), never from the path again; `test/joseph/files_test.exs` swaps a folder or a file for a link between the check and the open through `open/3`'s `:before_open` option.
The session page lists it and can delete it.
It is kept at archive, because the conversation may still show what is in it.
Range requests are honoured, for video.
A file goes out in pieces of 256 KB, and the request's process listens for the device being logged out (`Joseph.Auth.live_socket_id/1`) and looks before each piece; a logout ends the connection there, since the `content-length` has gone out and nothing else can say that the rest is not coming.
`JosephWeb.SendFile` does this for uploads (`JosephWeb.UploadsController`) too.
It also sends `x-accel-buffering: no`, so that nginx passes the file on as it comes: with its buffering on, nginx takes the whole file from the server at once and goes on sending it after the logout.
Tried by hand on 26 December 2026 behind nginx 1.30.8 with its default settings: whole files, ranges and HEAD requests came through as they do without nginx, and a logout stopped a file on its way.
A HEAD request gets the headers of the GET, and the file is not read.
Workers' instructions give the folder and address outright.

### Files in the conversation, and the image viewer

A message's Markdown is rendered once: `JosephWeb.Markdown.to_html/1` keeps the HTML in `JosephWeb.Markdown.Cache`, an ETS table under a hash of the text, of the app's own host (which decides what a link to a task's file becomes) and of the renderer as compiled, so nothing ever has to be invalidated.
It holds 32 MB of HTML at most and then drops what was read longest ago; a render that failed or ran out of time is not kept, and nor is `document/2`'s, which depends on where the document is.
A page is drawn twice for each visit, once for the HTTP reply and again when its LiveView connects, and without the cache a conversation of 900 messages cost the server half a second of Markdown each time.

In the conversation, `JosephWeb.Markdown` shows a picture from a files area in place, a Markdown document as a link to the document viewer, another page or document as a new-tab link and anything else as a download; pictures from any other address are not loaded.
A click on a picture opens it full screen in the same window: the `image_viewer` component in `JosephWeb.JosephComponents` is a native modal `<dialog>` that the `ImageViewer` hook opens and closes in the browser.
A link to a picture in a files area (`a.file-view`) opens in the same viewer, and the viewer steps through the pictures and picture links of one message.

### The document viewer

A link to a Markdown document in a files area (`a.file-markdown`, `.md` or `.markdown`, from `JosephWeb.Markdown` and the session page's file list, which links by `Joseph.Files.route/2`, the path with no host) opens in the document viewer: the `markdown_viewer` component, on the dashboard, the history reader (`/history/<number>`) and the session page (which has the image viewer too), with the `MarkdownViewer` hook in `assets/js/markdown_viewer.js` (pure parts tested in `assets/test/markdown_viewer.test.mjs`, and the hook itself in Chromium by `assets/test/markdown_viewer_dom.test.mjs`, which uses playwright-core from `dev/screenshots/node_modules` and a Chromium found as `dev/screenshots` finds one, and is skipped, saying why, without them; its Tab trap goes round the controls from wherever the focus is, a heading it moved to included, with `nextStop/3`).
The hook fetches `/documents/<session id>/<path>` (in the router's `:browser_json` pipeline, a cut-down `:browser` that also accepts JSON, with no `fetch_live_flash`, `put_root_layout` or `secure_cookie`, so a fetch may send `Accept: application/json`; `JosephWeb.DocumentController`: `Files.open/2`, then JSON with `html`, `title`, `name`, `raw`, `download`; 413 over `config :joseph, :documents, max_bytes:`, a megabyte, or when the HTML would pass `max_html_bytes`, four megabytes, and 422 for a file that is not UTF-8 or holds a NUL, as UTF-16 with no byte order mark does), whose HTML is `JosephWeb.Markdown.document/3`, which counts what it writes from the text as it goes (`escape/1` spends a budget kept in the process dictionary, since a reference link can be used any number of times) and stops at the limit; `to_html/1` does the same with two megabytes and then shows the message as written.
Every render runs in a process of its own (`within/3`, which is where the budget lives) with a heap limit and a time limit (`render_timeout`, five seconds, for a document; two for a message), because EarmarkParser's time grows with the square of the links in one paragraph (two thousand take it seconds).
That renderer is the conversation's without kept line breaks, with heading ids `md-<GitHub slug>`, `#` links as `a.doc-anchor`, relative links and pictures taken from the document's folder and dropped when they leave the task's files (every files address, in a message or a document, is resolved as a browser would resolve it, with `%2e%2e` and `.%2E` as `..`, needs a session ID as the server writes it, and goes out written afresh with each name encoded; two dots inside a name are a name), and `tabindex="0"` on `pre` and `table`.
Task lists (`[ ]`, `[x]`, each box named by its item's words through `aria-labelledby`, with ids `mdTask-<hash of the text>-<n>` that no heading anchor can take) and table alignment (`align-center`, `align-right` classes) are rendered in messages too.
The viewer sets its text in Merriweather and its headings in Playfair Display (the pair most of Chapel Screen's themes use; SIL OFL 1.1, Latin and Latin Extended woff2 files with their `OFL.txt` in `priv/static/fonts/`, `@font-face` in `app.css`), and code stays monospace.
The viewer is in the theme's flat `bg-base-100` and follows a change of theme live; it leaves the browser history alone, as the image viewer does, and its Escape gives way to the image viewer when that is open over it.

## The vault: `Joseph.Vault`

`Joseph.Vault`: the vault (`JOSEPH_VAULT_DIR`), with atomic writes and one writer per folder.
Writers take a folder's lock in the order they ask: `Joseph.Vault.Queue` hands out turns first come, first served, and the writer whose turn it is takes `:global`'s lock, which it then finds free, so a queue that restarts and forgets its turns never lets two writers in (until it is back, `locked/3` tries `:global` every 5 ms); `locked/3` takes `:timeout` and gives `{:error, :busy}` to a writer whose turn has not come within it (`:global` alone kept no queue and backed off for up to eight seconds).
`commit/2` changes several files of a folder as one (new files staged with `O_EXCL`, a replaced file kept under a hard link until the end, everything put back when a change fails); what it or `write/3` can leave behind is `.<name>.<random>.tmp` or `.old` (`leftover?/1`, `backup_of?/2`), which `sweep/3` puts right: the leftovers of each file are taken together, and its `:choose` function may say which copy to keep (`{:keep, path}`), to remove the file and every copy (`:remove`) or to touch nothing (`:leave`).
`commit/2` calls a function under `{Joseph.Vault, :step}` in the process dictionary after each step, so a test can stop it where a crash would.
Erlang has no `openat`, so a folder swapped for a link after the check is not caught.
It holds `named` workspaces (`promote_workspace` moves a finished task's scratch area there), the artefact store (`Joseph.Artefacts`, filled at `complete_task` and read by `list_artefacts`; `Vault.copy/4` copies each file from a handle `Joseph.VerifiedFile` opened, so a link swapped in while the copy waits is not followed, and a file with a second name is copied), the schedule files, the memory (`coordinator/`, `repos/`), the widgets (`widgets/`) and dictation's glossary and learned words (`dictation/`).
A `none` workspace is no directory at all.

## Memory: `Joseph.Memory`

`Joseph.Memory`: Joseph's memory (issue #47), modelled on Claude Code's auto memory and the same whichever harness runs Joseph.
One Markdown file per fact with front matter (`name`, `description`, `type` of `user`, `feedback`, `project` or `reference`, `source` of `user`, `inferred`, `task` or `imported`; the server stamps `created` and `modified`), and an index `MEMORY.md` in each folder.
Scopes: `:joseph` in the vault's `coordinator/` and `{:repo, name}` in `repos/<name>/` (configured repositories only).
`write/3` refuses bad front matter, files over 16 KB (index 64 KB), more than 500 files and anything in which `Joseph.Secrets.secret?/2` finds a secret (the text a change brings is checked before Joseph's session process is called, and the whole file again inside it); names are `[A-Za-z0-9][A-Za-z0-9._-]*\.md` with no subfolders, and `Joseph.Vault.resolve/2` refuses links.
Changes are broadcast on the `memory` topic.
`Joseph.MCP.MemoryTools` is the `memory` tool, with the Claude API memory tool's commands (`view`, `create`, `str_replace`, `insert`, `delete`, `rename`) on `/memories` (Joseph's own) and `/memories/repos/<name>`; each change is a `memory_changed` event in Joseph's log.
A worker whose workspace is a repository gets a `memory` tool with `view` alone on that repository's memory; other workers have none, and nobody has it while the switch (`Memory.enabled?/0`, the `memory` preference, Settings) is off.
`Joseph.Coordinator.memory/0` puts the rules and the index (`index_for_prompt/1`, 200 lines or 25 KB) after the AGENTS.md guidance, and `Joseph.Harness` puts the repository's index in a worker's instructions. Since the first review of PR #241 the index is masked whole before it is cut, and the `memory` tool's results are masked, for a file written under older rules, restored from a backup or edited by hand. `view` masks the whole file before it cuts the range it was asked for and numbers the lines, so a secret of several lines counts as one line in the numbers.
Workers suggest entries with `memory_suggestions` in `complete_task`, which reach Joseph in the `task_completed` report with `repo`.
The launch context has `memory`, and while it is true the Claude Code adapter starts Joseph's agent with `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`; Codex's `memories` feature is in the features turned off for Joseph.

### The overlay

`JosephWeb.MemoryComponent` is the memory overlay (`#memories-toggle` in the header, `#menu-memory` on a phone, `?memory=1` with `memory_scope` and `memory_file`; its ids begin `memories-` because the settings overlay's Memory section uses `memory-`). The list (`#memories-list`) is one scope's memories by type (`groups/1`) with the scope buttons; a row or the index's link (`#memories-index-open`) sends `show`, and the detail view (`#memories-file`) shows the file, edits it (`#memories-edit-form`, CRLF turned to LF) and deletes it (`#memories-delete`, `data-confirm`, with the index line). It passes `back` to the shell, so Back goes from the edit to the file and from the file to the list (see the shared shell in [workspaces.md](workspaces.md)); the form sends `draft` as you type and a Back keeps it as `{scope, file, text}` until Save or Cancel. What saving and deleting did goes in `#memories-status`. `JosephWeb.OverlayFeed` hands every `{:memory_changed, _}` on as `changed: [:memory]`, and the open overlay reads the list and the file again; the textarea keeps its text. `/memory` redirects to it (`JosephWeb.RetiredPageController`).
Nothing is sent to a running Joseph when the files change.
