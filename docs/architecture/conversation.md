# The conversation

What a message in the conversation with Joseph can carry: reactions, replies, attachments and stashed drafts, and the list of questions that wait for the user.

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
The dashboard's Reply button (`#messages-<seq>-reply` in `JosephWeb.ConversationComponents.bubble/1` with `reply`, hidden until hover or focus on a screen with a mouse) sends `reply`, and the dashboard keeps `reply_to` (a key of `JosephWeb.NeedsActions` and the words for the line) and draws `#message-reply` above the box (the composer's `above` slot; the `ReplyLine` hook in `assets/js/reply.js` cancels on Escape in the form, tested in `assets/test/reply.test.mjs`).
`Joseph.Coordinator.send_message/2` takes `reply_to` (a seq) and `resolve/2` drops one that is not a `user_notified` of the conversation in use.
An open question of an earlier conversation is named with its session and is answered too, with the whole question in the line: see [What needs the user](#what-needs-the-user-josephneeds).
`prepare/1` runs after `Joseph.Topics.prepare/1` in `Sessions.send_input/2`: it escapes `<joseph-reply-to` in every user body and puts `<joseph-reply-to message_id="<seq>">opening</joseph-reply-to>` first for a reply; the event keeps `reply_to` (`message`, `quote`, 200 characters, cut from Joseph's message once the whole of it is masked).
The reply's bubble begins with `#<id>-reply-to`, a link to `/history/<n>?at=<seq>` that `followReply` turns into a scroll when the message is on the page, and into a request to load back to it when the dashboard has not drawn it yet (see [The conversation a page at a time](web-ui.md#the-conversation-a-page-at-a-time)).
Reply stays on a message whatever has become of it, and a reply to a question that has an answer or is over is a further reply: `follow/2` adds `first_answer="…"` (the first answer, masked, cut to 200 characters and escaped) or `closed="…"` (the `settled_how`) to the line, in the transaction that queues the input, so that of two answers sent at once the later one is marked.
Reply in a row of the Needs you list uses the same line and the same box, and gets `<joseph-reply-to>` only for a message of Joseph's; the server says what the other answers are about in the text itself (`Joseph.Needs`).
`Joseph.Topics.project/1` files a reply under the original's topics as `reply` (between `default` and `classifier` in `@sources`), and `rebuild/1` replays `input_queued` for it.
`run.sh` has no shot of it yet.

## What needs the user: `Joseph.Needs`

`Joseph.Needs`: the rows of the "Needs you" group at the top of the task list, which are Joseph's questions (a `notify_user` with `reactions`), the tasks that wait, the paused chains and the pull requests.
The questions and pull requests are in the `needs` table (`Joseph.Needs.Need`), which `Joseph.Needs.project/2` writes from `insert_event!/2` in `Joseph.Sessions.Server` and from `Joseph.Sessions.CrashBudget`, in the event's own transaction, as `Joseph.Topics.project/1` does for topics.
The tasks and chains are not stored: `list/0` reads them with `Joseph.Tasks.list_tasks/1` and `attention: true`, which is the rule the task cards' labels already follow, and with `Joseph.Messages.paused/0`.
`list/0` reads everything in one deferred transaction, so the rows and the answers it puts on them are from one moment.

Each row is about a *matter*, named by a key: `question:<session>:<seq>`, `task:<session>:<seq of its question>` or `pull:<url>@<head>`.
A question of Joseph's has several `keys`: its own, the key of the open question of the task it is about, and those of the open pull requests whose address is in its text (`shared_keys/2`).
A row whose key a question in the list has is not drawn (`tasks/1`, `uncovered/1`), so one matter is one row.
Another commit and another question of the task have another key and are another matter.

A question is tied to a task only when Joseph named the task in `about`: the `user_notified` event has `tasks_source`, which is `about` then and `turn` when the server worked the tasks out, and `named_task/1` takes no task from the second.
Such a question waits for the task's answer (`waits`) when the task had a question of its own open as the message was sent (`Joseph.Sessions.open_question/1`), which a task that waits only for a permission request has not.
`waits` lasts as long as the task's question: when the task leaves `waiting_input`, and when it asks again (`input_requested`), `carried_on/2` settles the open questions that have it.
A task that is marked with `attention` has its row whatever questions there are about it.
A task that waits with no question of its own has no row, because it waits for a permission request, which is a card above the conversation and is counted there.
`settled_how` records why a question went: `answered` (a button), `replied`, `withdrawn` and `replaced` (`replaces`, or a later question that waits for the same task's answer), `pull_request` (a pull request it names has other commits, or was merged or closed), `lapsed`, `settled` (`needs_you`), and `task` (the question of the task it waited for is over, or the task was archived).
Two questions about one task both stay unless the first has `waits`, so a report that needs two decisions gets two rows.
A question that is sent straight to Later, with `later` or `default`, never has `waits`, whatever task it names.
The archive settles only the rows that are in the list, so a row in Later stays, and `open_about?/1` does not count it.
`Joseph.Tasks.notify_user/6` takes `:title` and `:replaces` in its last argument, checks them (`Joseph.Needs.title/1`, a seq of a `user_notified` of the caller's own session) and puts them in the event as `title` and `replaces`.
`Joseph.History.Masks` does not project those two fields, nor the `session`, `conversation` and `chosen` of a `reply_to`, so agents reading the history do not get them.
Nothing fills the table in from logs older than it, which is why old messages with buttons do not flood the list.
Nothing rebuilds it either: a replay would need the time to start from and each task's status as it was when the question was asked, where `project/2` reads the task as it stands.
With 20,000 settled rows, 20,000 answers and a log of 100,000 events, `list/0` and `count/0` each took about 2.5 ms, claiming an answer 0.3 ms and the look for an answer at a delivery 0.04 ms (29 December 2026).
`list/0` and `count/0` read only the open rows, through the index on `settled_at`, and the look at a delivery goes to `needs_answers` by its index and reads no log.
`open_question/1` reads a task's log from its end back to the question and then only the events after it, so the length of the log does not count: with five waiting tasks of 15,000 earlier events each `list/0` took 1.4 ms.
Events written after the question while the task still waits are all read, and 15,000 of them for each of the five tasks made it 24 ms.

A matter has one answer, a row of `needs_answers` (`Joseph.Needs.Answer`), and a unique index on `key` over the rows that are not `closed` refuses a second.
`queue_input/3` in `Joseph.Sessions.Server` calls `Joseph.Needs.admit/3` in the transaction that queues an input, whoever it is from and wherever it was given: a button in a row, the message's own buttons, a reply, a task's page, or Joseph's `send_to_task`.
`admit/3` works out the keys from what the input names: `reaction` or `reply_to` for a question, `pull` for a pull request, `question` for a task.
It answers `{:ok, answers}`, which goes into the `input_queued` event as `answers`, or `{:ok, nil}` for a message that answers nothing.
A typed `reply_to` (one without `chosen`) to a question that has an answer or is over gets `{:ok, %{follows: earlier}}`: it is queued with no `answers`, so `project/2` changes no row, and `carry/2` still names the commits in the question's keys, never a newer one.
`repeated?/2` refuses such a reply as `{:answered, words}` when the last reply to that message in the conversation says the same, which is how two devices send one message once; one that was cancelled or did not arrive does not count.
An answer that is held (`:unconfirmed`) still has to be sent again or dropped before the question takes another.
The refusals are `{:answered, words}` with the answer there is, `:question_settled` for a matter that is over, `{:question_open, seq, question}` for a message without `question` to a task that waits for an answer, `:unconfirmed` while an earlier answer is held, and `:no_commit` for a button about a pull request whose commit is not known.
A message with buttons that has no row, because it is older than the table, takes its button as before, once by its idempotency key.
`carry/2` adds to the input's text what the answer is about, so an answer means the same however late it is read: a task gets its question quoted, and Joseph gets the address and the commit of each pull request, which the question's row shows as well.
`Joseph.Replies` gives Joseph a question in full, with its choices.
`Joseph.Reactions.choose/4` returns the first input for a repeat of the same choice and turns `:question_settled` into `:closed` or `:lapsed`.

An answer given to Joseph settles every question that has one of its keys, and `list/0` keeps the row, with the answer on it, until the input is delivered.
One given to a task leaves the question open until the task goes on.
When Joseph passes an answer on with `send_to_task`, `Answer.claim!/2` moves the record to the task's input and keeps the user's words.
`askable/2` refuses a `notify_user` about a matter while the user's answer to it is on its way.
Once Joseph has had an answer it may ask about the matter again, which closes that answer.

`project/2` reads `input_cancelled`, `input_dropped`, `input_undelivered` and `input_unconfirmed`. An agent that goes away with an answer typed and unconfirmed leaves it `undelivered`, where another input would be queued again, and so does a session whose restarts are used up (`Joseph.Sessions.CrashBudget`). It is still an answer when its pull request was merged meanwhile (`Joseph.Needs.Answer.sent_as/2`).
The answer is then `unclear`, `reopen/1` opens the question again, and the row says that the answer may or may not have arrived.
No timer decides anything here and the server does not send the words again.
The user answers anew, says that it arrived (`arrived/2`, which a task that still waits at that question rules out), or settles a held input with Send again or Drop, as on the task's page.
A late `input_delivered` makes the answer `answered` again.
An unclear answer about the commit or the question before is shown on the row that followed, as `:earlier`, and is no answer to it.
`Joseph.Reactions.of/1` leaves a choice out whose input was cancelled, dropped or left undelivered.

A question that closes with no answer, for a reason Joseph did not give, gets `owed` in the same statement (`settle/5`).
`tell_closed/0`, in `check/2`, sends Joseph one message for each and clears the mark once it is queued, so with no conversation in use the message waits.
`closed/2` says how a question was settled without a button, for the conversation to draw its buttons grey, and `open_about?/1` holds a finished task back from the automatic archive ([workspaces.md](workspaces.md)).

Later is a date in `until`: a row with one is listed with `:later` and is outside `count/0`.
`notify_user`'s `later` (`at`, `task`, `when`) and `default` are checked by `later/4`, which `Joseph.Tasks.notify_user/6` calls, and are kept in the event's `later` (`until`, `task`, `when`, `default`), which `project/2` copies to `until`, `until_task`, `until_words` and `default`.
`when` and `default` are kept as they were written, on one line and without a leading "when" or "then": one of more than 200 characters is refused, never cut, and an empty one counts as not given.
`at` is read on the user's clock (`Joseph.Schedules.Zone.of_user/1`); without it `until` is 14 days on, and for a `default` seven days on, when the question lapses.
Nothing marks a row as due when its task ends or its pull request goes: one query in `check/2` finds the rows whose date has come, whose `until_task` has ended or whose `until_pr` has no open row, so a task that ends as the row is written is found all the same.
`Joseph.Needs.Watch` is a child of the application and runs `check/2` once a minute (`:needs_watch`, which is `nil` in tests and leaves the process out; they call `check/2` with a time and a function in place of `Joseph.Push.notify/2`): a row that is due is back in the list (`back_at`, which its age is counted from, with what it waited for cleared) with a push notification, or has lapsed (`settled_how` `lapsed`) when it has a `default`.
Each of the two is one `UPDATE … RETURNING` on the open rows, so a row the user answers in that moment is answered or lapsed and never both, and the notifications go last, because a push waits for a service outside.
A question that lapsed is one of those Joseph is told of (`owed`, key `needs-lapsed:` and the row's id).
`Joseph.Reactions.choose/4` answers `:lapsed` for a button of a question that has lapsed.
Once in seven days Joseph is sent the rows older than 14 days (`needs-old:`, found again in `inputs` by that key and the sender `server`, through the index on the two).
`now/2` is the row's Now button (`:ok`, or `:error` for a row that was not waiting), `needs_you/3` is the `needs_you` tool (`settled_how` `settled`), `room/3` is the limit of twelve, and `hand_over/1`, from `Joseph.Coordinator.create/0`, tells a new conversation of the open questions (`needs-open:`).
A move to Later or back, a lapse and a `settle` are written straight to the table and are in no log, so they broadcast `{:needs_changed, messages}` on the topic of `subscribe/0`, with the `{session_id, seq}` of each question that closed.
`closed/2` tells `JosephWeb.ConversationComponents.message/2` how an unanswered question closed, and the bubble then draws its buttons flat and grey (`reaction_options/1` with `closed`) with `#messages-<seq>-closed` under them, in the dashboard and in the history reader.
`Joseph.History.Masks` does not project `later`.

A pull request is a row of kind `pull_request`, which `project/2` writes for a task's `pr_recorded` event: the task as `session_id`, 0 as `seq` and the address as `title`, so a task has one, for the newest address it reported.
The address is kept as `Joseph.Workspaces.github_pull_request/1` gives it, without what follows the number, and only an address on github.com gets a row, whatever `GH_HOST` says, because `gh` would connect to any host it is given.
A pull request that several tasks reported has a row for each, and the rows with one `title` are one thing: `list/0` and Joseph's list show it once, `pull_requests/3` asks about it once, and `needs_you` and `now/2` change all of its rows (`same/1`).
A task that reports it afterwards has a new row, in the list, so the pull request is listed again.
`Joseph.Sessions.note_pull_request/1` looks for the pull request of a task that reported none, with `Joseph.Workspaces.pull_request/1`, before `Joseph.Tasks.fail_task/2` ends it and before `Joseph.Sessions.cancel/2` does, as `complete_task` does, because a session that has closed records no address.
A task that the server itself fails, as when its agent cannot be started again, is not asked about and has no row unless it reported the address.
`pull_requests/3` asks about each address with `Joseph.Workspaces.pull_request_review/1`, four at a time, and keeps the answer in `state` (`draft`, `pending`, `failed`, `passed`, `open`) and `head`, the hash of the commit that answer is about; `:merged` and `:closed` settle the rows (`settled_how` `merged`, `closed`), which makes the rows whose `until_pr` is one of its tasks due at the next `check/2`, and `:unknown` changes nothing.
When the commit is another than the one kept, or the pull request is merged or closed, the open questions that name it are settled as `pull_request`, in Later too.
`pull_request_review/1` gives `gh` the repository as `github.com/owner/name`, reads the first line of the answer that begins with `{`, and logs an answer it cannot read and returns `:unknown`, so a malformed answer never stops the watch.
A check that waits for an approval (`WAITING`) counts as neither running nor failed.
`Joseph.Needs.Watch` calls it after each `check/2`, so that a slow answer holds up no date, lapse or reminder, with `new: true` (only the rows with no `state` yet) except at every fifth look, so GitHub is asked about each pull request every five minutes and there is no timer or setting of its own.
A row GitHub never answers about has no `state` and is asked about every minute.
`check/2` itself asks about the pull requests in Later that are due (`due: true`) before it brings them back, and notifies only of the rows `list/0` then has outside Later, by the title they have there: a pull request that was merged meanwhile, and one a question covers, comes back unannounced.
One lookup is one GraphQL request that costs one point of the 5,000 an hour GitHub gives a signed-in user (measured from the response's `X-RateLimit-Used` on 27 December 2026), so an open pull request takes twelve an hour.
`list/0` leaves a pull request out until GitHub has answered and a task that reported it has ended, and while a question in the list has its key (`uncovered/1`).
A question that was sent straight to Later covers none.
A `draft` or `pending` row with no `until` is listed with `:later` and no date (`later.github`), and `check/2` sends no notification for a row that comes back in such a state.
`count/0` counts the rows of `list/0` that are not in Later.
`later/4` takes `pr`, a task with an open pull request row, kept as `until_pr`; `find/1` takes `p-` ids, so `needs_you` moves and settles a pull request's row as it does a question's, and `room/3`, the weekly reminder and `hand_over/1` read questions only.
The migration that adds `state` and `until_pr` also inserts a row for each task that is not archived and has such an address, one that is still going included, since no `pr_recorded` event will come for those: a task that ends with the address it has records none.
A task that was archived before the update and is brought back afterwards has no row.
A test gives `pull_requests/3` a function in place of GitHub, and `config :joseph, :gh` names a stand-in script for `pull_request_review/1`.

A question outlasts its conversation.
`Joseph.Reactions.choose/4` on a conversation that has ended (`choose_earlier/4`) and a reply from the row both go through `Joseph.Coordinator.send_message/2` with `reply_to` as a map (`session`, `message` and, for a button, `chosen`), and `admit/3` takes them by the question's own key as it does any other.
The question Joseph is given ends with the choices its buttons offered, each label masked (`choices/1` in `Joseph.Replies`), because an agent of a new conversation never saw the buttons.
`Joseph.Topics.project/1` does not file such a reply under the earlier message's topics, since they belong to another conversation.

The page's part is `JosephWeb.NeedsComponents` and `JosephWeb.NeedsActions`, described in [web-ui.md](web-ui.md#the-needs-you-group).
The migration `20270129090000` adds the table and gives each open question its keys, and each input that was still queued its answer, from the `inputs` table and the event each row names, so a long history costs it nothing.
Rolling it back keeps `needs_answers`, so migrating again finds the answers.
The tests are `test/joseph/needs_test.exs`, `test/joseph/needs_one_answer_test.exs` (one test for each way an answer went wrong in the reviews of pull request #284), `test/joseph/needs_answers_migration_test.exs` and `test/joseph_web/live/dashboard_needs_test.exs`.
`dev/screenshots/seed.exs` inserts its events itself, which runs no projection, so it also inserts the one `Joseph.Needs.Need` of its demo. Its pull requests are on another host than github.com and have no rows.

## Stashed drafts: `Joseph.Drafts`

`Joseph.Drafts`: stashed drafts, the messages the user put aside in the dashboard's conversation.
They are rows in `drafts`, one list for every device, and each change is broadcast on the `drafts` topic.
The `Composer` hook (`assets/js/hooks.js`) sends `stash_draft` with the text of the box, because the server never sees that text otherwise, and `take_draft` with whether the box is empty, and clears or fills the box only when the server has answered.
The user sees one stash button at most, inside the box's outline.
The server draws two in one place (`#draft-stash`, and `#drafts-open` when there are drafts), both with the count.
The hook keeps the class `has-text` on the box while it holds more than white space, and a rule in `assets/css/app.css` shows the one that fits: stash while there is text, restore (which opens the list) while the box is empty.
A draft is only handed back to an empty box, so there is no swap: `take_draft` without `empty: true` is refused and the draft stays in the list.
The same hook keeps the box's text (`data-keep`: `joseph:message` on the dashboard, `joseph:input:<session id>` on a task's page), so a reload, such as `JosephWeb.StalePage`'s after an update, does not lose it. Each tab keeps its own in session storage, so a reload brings back that tab's text and never another's; a copy in local storage (`<name>:shared`, marked with the tab that wrote it) is for a tab with none of its own (a new tab, the Android app started again). Only a change made in a tab writes that copy, never a tab starting with it or reconnecting, and a box that empties takes the copy away only if its tab wrote it. A draft that a script from before 19 December 2026 kept is the bare text under the name itself; a tab with nothing newer starts with it and takes it away once it changes or sends it. When a tab's own copy cannot be written it is removed, so that a reload takes the newer copy in local storage. `assets/test/composer_keep_dom.test.mjs` checks this with two tabs in Chromium. Files chosen and not yet sent are lost at a reload: a page cannot give a file input its files back, and LiveView's uploads start only from one.

Each message goes with a key, which the hook puts in the form's hidden `message[key]` (`[data-message-key]`) as it is sent and `JosephWeb.ComposerComponents.message_key/2` turns into the input's idempotency key, `composed:<key>`, with `:reply:` and the key of what it answers after it for a reply.
A send of the same text before the server has said it has the message (`composer:clear`) uses the same key, so a second press, a reconnection or a reload delivers it once. New files, a changed text or a box that was emptied in between make a new key. The text and key of the last send are in session storage as `<name>:attempt`.
On a task's page the hidden `message[question]` (`[data-question]`) names the question that waits. The `Composer` hook remembers the one shown when the text was begun and sends that, so words begun under one question are refused under the next. After the refusal (`composer:refused`) the text belongs to the question shown.
`JosephWeb.AttachmentUploads.deliver/6` asks its `admit` function before it stores a file, so a refused answer keeps its files. When a file cannot be stored, the text and the reply stay and the notice says to attach the files again.
When a session gives no answer in time (`{:error, :unanswered}`, see [sessions.md](sessions.md)), `JosephWeb.AttachmentUploads.deliver/6` holds the message: the text stays in the box, `#attachments-pending-notice` says to send it again, and files that are stored already wait in `unconfirmed_files` with the message's key (`unconfirmed_key`, `data-unconfirmed` on the form).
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
The LiveView side is `JosephWeb.AttachmentUploads` (`init/1` in `mount`, `deliver/6` in the `send` event; uploads are LiveView's, with `auto_upload`) and `JosephWeb.AttachmentComponents`.
`JosephWeb.AttachmentWriter` holds a file that is uploading or waiting to be sent in `<uploads>/.staging` (0700, files 0600), because LiveView's own writer uses the system's temporary directory, which other users can read; the `Attach` hook in `assets/js/attachments.js` opens the chooser and takes pastes.
The file input is in a form of its own, so the message box still sends nothing to the server as it is typed in.
In tests, give each file a `file_input/4` of its own: LiveView's test client ends every upload of one input when one of them is consumed or cancelled.
Attachments are kept until deleted by hand and are outside the vault.
Stashing a draft leaves pending files in the box.
