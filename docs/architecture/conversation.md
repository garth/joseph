# The conversation

What a message in the conversation with Joseph can carry: reactions, replies, attachments and stashed drafts.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## Reactions: `Joseph.Reactions`

`Joseph.Reactions`: emoji reactions in the conversation, both ways.
Joseph's `react_to_user` tool writes a `reacted_to_user` event that names the latest message the user typed that its agent has been given (Joseph is shown no numbers for the user's messages, so the tool takes none), and a later reaction on the same message replaces an earlier one.
The event's `quote` is the start of the user's own text, or the files' names for a message of attachments alone, masked whole (`Joseph.Secrets`) before it is cut; since the review of PR #172 the body of a `user_reaction` masks its quote of Joseph's message the same way, and its label.
The session server counts such a reaction as the turn's answer when the turn began with something from the user, and then passes on no terminal text; in a turn that began with a report it does not count.
`notify_user` takes `reactions`, one to four options that are each one emoji with an optional label, kept in the `user_notified` event.
When any option has a label, the buttons sit inside the message under its text, each with its label shown beside the emoji, and wrap onto as many lines as they need; options with no labels are emoji alone on the message's bottom right corner, with tooltips.
`choose/4` takes the user's choice, only among those options and once for each message (the input's idempotency key is `reaction:<seq>`), and sends it to Joseph as an input from the user whose body is a JSON object of type `user_reaction` and whose `input_queued` event has `reaction`.
The dashboard shows a reaction on the message it answers (`JosephWeb.ReactionComponents`, and the `emoji` class in `assets/css/app.css` for the device's emoji font) and never as a message.
A reaction sends no push notification.
`emoji/1` decides what one emoji is, from code point ranges, so check it when Unicode adds a block.
`test/joseph/mcp_test.exs` sends emoji through a bridge process in a tool call and reads them back in its result.

## Replies: `Joseph.Replies`

`Joseph.Replies`: a message from the user that replies to one of Joseph's.
The dashboard's Reply button (`#messages-<seq>-reply` in `JosephWeb.ConversationComponents.bubble/1` with `reply`, hidden until hover or focus on a screen with a mouse) sends `reply`, and the dashboard keeps `reply_to` and draws `#message-reply` above the box (the composer's `above` slot; the `ReplyLine` hook in `assets/js/reply.js` cancels on Escape in the form, tested in `assets/test/reply.test.mjs`).
`Joseph.Coordinator.send_message/2` takes `reply_to` (a seq) and `resolve/2` drops one that is not a `user_notified` of the conversation in use.
`prepare/1` runs after `Joseph.Topics.prepare/1` in `Sessions.send_input/2`: it escapes `<joseph-reply-to` in every user body and puts `<joseph-reply-to message_id="<seq>">opening</joseph-reply-to>` first for a reply; the event keeps `reply_to` (`message`, `quote`, 200 characters, cut from Joseph's message once the whole of it is masked).
The reply's bubble begins with `#<id>-reply-to`, a link to `/history/<n>?at=<seq>` that `followReply` turns into a scroll when the message is on the page, and into a request to load back to it when the dashboard has not drawn it yet (see [The conversation a page at a time](web-ui.md#the-conversation-a-page-at-a-time)).
`Joseph.Topics.project/1` files a reply under the original's topics as `reply` (between `default` and `classifier` in `@sources`), and `rebuild/1` replays `input_queued` for it.
`run.sh` has no shot of it yet.

## Stashed drafts: `Joseph.Drafts`

`Joseph.Drafts`: stashed drafts, the messages the user put aside in the dashboard's conversation.
They are rows in `drafts`, one list for every device, and each change is broadcast on the `drafts` topic.
The `Composer` hook (`assets/js/hooks.js`) sends `stash_draft` with the text of the box, because the server never sees that text otherwise, and `take_draft` with whether the box is empty, and clears or fills the box only when the server has answered.
The user sees one stash button at most, inside the box's outline.
The server draws two in one place (`#draft-stash`, and `#drafts-open` when there are drafts), both with the count.
The hook keeps the class `has-text` on the box while it holds more than white space, and a rule in `assets/css/app.css` shows the one that fits: stash while there is text, restore (which opens the list) while the box is empty.
A draft is only handed back to an empty box, so there is no swap: `take_draft` without `empty: true` is refused and the draft stays in the list.
The same hook keeps the box's text (`data-keep`: `joseph:message` on the dashboard, `joseph:input:<session id>` on a task's page), so a reload, such as `JosephWeb.StalePage`'s after an update, does not lose it. Each tab keeps its own in session storage, so a reload brings back that tab's text and never another's; a copy in local storage (`<name>:shared`, marked with the tab that wrote it) is for a tab with none of its own (a new tab, the Android app started again). Only a change made in a tab writes that copy, never a tab starting with it or reconnecting, and a box that empties takes the copy away only if its tab wrote it. A draft that a script from before 19 December 2026 kept is the bare text under the name itself; a tab with nothing newer starts with it and takes it away once it changes or sends it. When a tab's own copy cannot be written it is removed, so that a reload takes the newer copy in local storage. `assets/test/composer_keep_dom.test.mjs` checks this with two tabs in Chromium. Files chosen and not yet sent are lost at a reload: a page cannot give a file input its files back, and LiveView's uploads start only from one.

Each message goes with a key, which the hook puts in the form's hidden `message[key]` (`[data-message-key]`) as it is sent and `JosephWeb.ComposerComponents.message_key/2` turns into the input's idempotency key, `composed:<key>`, with `:reply:<seq>` after it for a reply.
A send of the same text before the server has said it has the message (`composer:clear`) uses the same key, so a second press, a reconnection or a reload delivers it once. New files, a changed text or a box that was emptied in between make a new key. The text and key of the last send are in session storage as `<name>:attempt`.
When a session gives no answer in time (`{:error, :unanswered}`, see [sessions.md](sessions.md)), `JosephWeb.AttachmentUploads.deliver/5` holds the message: the text stays in the box, `#attachments-pending-notice` says to send it again, and files that are stored already wait in `unconfirmed_files` with the message's key (`unconfirmed_key`, `data-unconfirmed` on the form).
Those files are listed in the box (`#attachments-pending-<file id>`, `data-state="unconfirmed"`) and go only with a send that has the same key. A message with another key is held, with a notice that says why, until the first is sent again unchanged or the files are taken off the box with their own button. The hook keeps the first message's key meanwhile. A file taken off stays stored and has to be attached again to go with another message. A reload forgets the files, as it does any that are not sent.
Keys belong to a session, so a message sent again after Joseph's conversation was reset can be in both. The tests are `test/joseph_web/live/slow_send_test.exs` and `assets/test/composer_key_dom.test.mjs`.

## The message box on a narrow screen

Under 40rem the send button is inside the box's outline (`#<id>-box`, `.composer-box` in `assets/css/app.css`) with the others, at the bottom right.
Text that fits on one line stays beside the buttons. Longer text goes above them across the whole width: `place()` in the `Composer` hook puts `stacked` on `#<id>-composer`, which the server leaves alone.
The hook measures the text beside the buttons at each change, so only the text decides, and focus changes nothing.
On the dashboard the box grows upwards from its foot, so no button moves when the text goes above them.
The send button still follows the box in the page, so the focus order is what is seen: the box reaches under it with a negative margin, and `::after` keeps its place in the row. Neither `.composer-box` nor `#<id>-composer` may be positioned, because the panels above the box are placed against the form.
The box grows to six lines (`data-max-lines`). With the buttons beneath and under 480 pixels of the page in view, as with the keyboard open, it stops at four, which is no taller than six lines beside the buttons were.
On a touch screen every button in the box is 44 pixels each way. The discs of the send button and of a microphone that is recording are drawn smaller, by a transparent border.
A press in the button row beside the buttons focuses the box.
`assets/test/composer_layout_dom.test.mjs` checks the layout in Chromium, and in WebKit with `DOM_TEST_BROWSER=webkit`.

## Attachments: `Joseph.Attachments`

`Joseph.Attachments`: files the user attaches to a message, on the dashboard and on a session's page.
Each is `<uploads>/<id>/<stored name>` in the uploads location (`Joseph.Paths.get(:uploads)`, `JOSEPH_UPLOADS_DIR`, `services.joseph.paths.uploads`), with a row in `attachments`.
The id is a random UUID, the folder has mode 0700 and the file 0600, and the browser's name is only ever display text: `safe_name/1` makes the name on disk.
`store/4` refuses a file over the limit, a type that is not taken, and a location inside the workspaces, the scratch areas or a listed repository.
The limits are `config :joseph, :uploads` (25 MB a file, 10 files a message, any type; `JOSEPH_UPLOAD_MAX_MB`, `JOSEPH_UPLOAD_MAX_FILES`, `JOSEPH_UPLOAD_TYPES`).
`Joseph.Sessions.send_input/2` passes every input through `prepare/1`: the body the agent gets is the text, then a `<joseph-attachments>` block with each file's id, name, type, size and absolute path, and any `<joseph-attachments` in the text itself is rewritten to begin `&lt;`, so only the server can write a block.
The `input_queued` event keeps the user's own text as `text` and the files as `attachments`, which is what the conversation draws; a session page's log shows `body`, block and all.
`start_task` and `send_to_task` take `attachments`, a list of ids, and `fetch_for/2` takes only ids of files sent to the calling session.
`JosephWeb.UploadsController` serves `/uploads/<id>/<stored name>` to logged-in browsers: the type is the server's own finding (`content_type/2`, from the first bytes and the extension), PNG, JPEG, GIF, WebP and AVIF go out inline, and everything else, HTML and SVG included, is a download of type `application/octet-stream` (an SVG keeps its type so that `img` can show it).
The LiveView side is `JosephWeb.AttachmentUploads` (`init/1` in `mount`, `deliver/5` in the `send` event; uploads are LiveView's, with `auto_upload`) and `JosephWeb.AttachmentComponents`.
`JosephWeb.AttachmentWriter` holds a file that is uploading or waiting to be sent in `<uploads>/.staging` (0700, files 0600), because LiveView's own writer uses the system's temporary directory, which other users can read; the `Attach` hook in `assets/js/attachments.js` opens the chooser and takes pastes.
The file input is in a form of its own, so the message box still sends nothing to the server as it is typed in.
In tests, give each file a `file_input/4` of its own: LiveView's test client ends every upload of one input when one of them is consumed or cancelled.
Attachments are kept until deleted by hand and are outside the vault.
Stashing a draft leaves pending files in the box.
