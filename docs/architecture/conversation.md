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
The dashboard's Reply button (`#messages-<seq>-reply` in `JosephWeb.ConversationComponents.bubble/1` with `reply`, hidden until hover or focus on a screen with a mouse) sends `reply`, and the dashboard keeps `reply_to` and draws `#message-reply` above the box (the composer's `above` slot; the `ReplyLine` hook in `assets/js/reply.js` cancels on Escape in the form, tested in `assets/test/reply.test.mjs`).
`Joseph.Coordinator.send_message/2` takes `reply_to` (a seq) and `resolve/2` drops one that is not a `user_notified` of the conversation in use.
An open question of an earlier conversation is named with its session and is answered too, with the whole question in the line: see [What needs the user](#what-needs-the-user-josephneeds).
`prepare/1` runs after `Joseph.Topics.prepare/1` in `Sessions.send_input/2`: it escapes `<joseph-reply-to` in every user body and puts `<joseph-reply-to message_id="<seq>">opening</joseph-reply-to>` first for a reply; the event keeps `reply_to` (`message`, `quote`, 200 characters, cut from Joseph's message once the whole of it is masked).
The reply's bubble begins with `#<id>-reply-to`, a link to `/history/<n>?at=<seq>` that `followReply` turns into a scroll when the message is on the page, and into a request to load back to it when the dashboard has not drawn it yet (see [The conversation a page at a time](web-ui.md#the-conversation-a-page-at-a-time)).
`Joseph.Topics.project/1` files a reply under the original's topics as `reply` (between `default` and `classifier` in `@sources`), and `rebuild/1` replays `input_queued` for it.
`run.sh` has no shot of it yet.

## What needs the user: `Joseph.Needs`

`Joseph.Needs`: the rows of the "Needs you" group at the top of the task list, which are Joseph's questions (a `notify_user` with `reactions`) and the tasks that wait.
The questions are in the `needs` table (`Joseph.Needs.Need`), which `Joseph.Needs.project/2` writes from `insert_event!/2` in `Joseph.Sessions.Server`, in the event's own transaction, as `Joseph.Topics.project/1` does for topics.
The tasks are not stored: `list/0` reads them with `Joseph.Tasks.list_tasks/1` and `attention: true`, which is the rule the task cards' labels already follow.
A question is tied to a task only when Joseph named the task in `about`: the `user_notified` event has `tasks_source`, which is `about` then and `turn` when the server worked the tasks out, and `named_task/1` takes no task from the second.
A question waits for a task's answer (`waits`) when it stands for the task (`stands_for`, below) and the task had a question of its own open as the message was sent (`Joseph.Sessions.open_question/1`), which a task that waits only for a permission request has not.
`waits` lasts as long as the task's question: when the task leaves `waiting_input`, and when it asks again (`input_requested`), the open questions that have it are settled as `task`.
A question that stands for several tasks then waits for the next of them whose question is still open, and is settled when none is left.
While such a question holds, no task it stands for has a row for its own question.
A question from before `stands_for` can have `waits` without it, and hides nothing.
A new question that `waits` for a task settles every open one that waits for the same task as `replaced`, whichever of its tasks that is, so one waiting task never has two.
A task that is marked with `attention` has its row (`stopped/2`), and so has each paused chain (`paused/2`, from `Joseph.Messages.paused/0`): the kind is `task`, `chain` is set and the id is `c-<chain>`, whatever else either of its tasks needs.
A question takes the place of a waiting or stopped task, a chain or a pull request only when Joseph named it in `stands_for`, which `Joseph.Needs.stands_for/2` checks.
The `user_notified` event keeps each as a reference in the form of `Joseph.Needs.Decision`: the subject with its version as Joseph asked (`task:<id>@<event>`, `chain:c_<id>@<pause>`, `pr:<url>@<head>`, with GitHub's last word for a pull request).
GitHub is asked as the message is sent, so that a question about a pull request that is merged or closed is refused; when GitHub gives no answer the version is `none`, and then only the end of the pull request is a change.
`stands?/4` compares subject and version, so a question hides just the stop, the pause or the commit it was asked about, for as long as it is open and while the answer to it holds (below).
One that was sent straight to Later hides nothing.
A pull request may go on from `open` or `pending` to `pending` or `passed` without the question losing its sense (`fits?/2`).
With another commit, any other word of GitHub's, a merge or a close, `pull_requests/3` settles the question as `changed`, in Later too, and tells Joseph (`needs-changed:`).
It does so at its regular look only, so that can be five minutes later.
A question sent while GitHub was being asked is left alone by that answer, which is older than the question.
An answer can be read long after it was given, so what Joseph gets of it says which commit or pause it is about: `decides` in the `user_reaction` and in the `<joseph-reply-to>` line (`Joseph.Needs.decides/1`).
A task in `about` or an address in the text hides nothing, because the server cannot tell from either whether the answer decides the matter.
A prompt in a terminal, a message that is held and a task gone quiet are not in `@stops`, so those keep their row whatever Joseph asked.
A task that waits with no question of its own has no row, because it waits for a permission request, which is a card above the conversation and is counted there.
If Joseph does not pass the answer on within ten minutes of getting it, the task has a row again.
`settled_how` records why a question went: `answered` (a button), `replied`, `withdrawn` and `replaced` (`replaces`, or a later question that waits for the same task's answer), `changed` (a pull request it stands for is no longer as it was) and `task` (the question of the task it waited for is over, or the task was archived).
Two questions about one task both stay unless the first has `waits`, so a report that needs two decisions gets two rows.
A question that is sent straight to Later, with `later` or `default`, never has `waits`, whatever task it names: it stands for no task, and neither the task's answer nor a new question about the task settles it.
The archive settles only the rows that are in the list, so a row in Later stays, and `open_about?/1` does not count it.
A question that had `waits` and was moved to Later with `needs_you` keeps it, and so still stands for its task.
`Joseph.Tasks.notify_user/6` takes `:title` and `:replaces` in its last argument, checks them (`Joseph.Needs.title/1`, a seq of a `user_notified` of the caller's own session) and puts them in the event as `title` and `replaces`.
`Joseph.History.Masks` does not project those two fields, nor the `session`, `conversation` and `chosen` of a `reply_to`, so agents reading the history do not get them.
Nothing fills the table in from logs older than it, which is why old messages with buttons do not flood the list.
Nothing rebuilds it either: a replay would need the time to start from and each task's status as it was when the question was asked, where `project/2` reads the task as it stands.
With 20,000 settled rows `list/0` and `count/0` each took about 4 ms (27 December 2026), as both read only the open rows through the index on `settled_at`.
`open_question/1` reads a task's log from its end back to the question and then only the events after it, so the length of the log does not count: with five waiting tasks of 15,000 earlier events each `list/0` took 1.4 ms.
Events written after the question while the task still waits are all read, and 15,000 of them for each of the five tasks made it 24 ms.

`Joseph.Needs.admit/3` is the one place that decides whether an answer or a press is still taken.
`queue_input/3` in `Joseph.Sessions.Server` calls it in the transaction that queues an input of the user's, so two answers sent at once cannot both pass, and an input it refuses is not queued (`{:error, :question_settled}` or `{:error, :decision_changed}`). An input whose key the session has already is answered with that input before any of this.
An input from a row carries `:decision`, the `action` and the `refs` of the rows it is about, and is taken only while `list/1` has a row with each of those references, the row offers the action (`allowed?/2`) and the session is the one it belongs to.
`Joseph.Needs.Decision` has the format of a reference, why each part is in it and what becomes of a decision; the `input_queued` event keeps the decision, and `project/2` writes a row of `needs_decisions` from it, which counts the attempts and is unique for each.
An answer to a question is written down there also when it came without a reference.
A decision then goes where its input goes, by the events of the log.
It is *on its way* until the input is delivered, with no limit of time, so a second answer cannot be queued behind the first.
It is *given* once `input_delivered` sets `delivered_at`, and holds for as long as the agent has to act on it: an hour for `merge` and `fix`, because a merge may wait for the checks of the one before it, and otherwise ten minutes (`within/1`).
It is *lost* once the input is cancelled, dropped or left undelivered (`lost_at`), and the row is back at once with the next attempt in its reference.
`holds?/2` is that rule, for tasks, chains, pull requests and questions alike.
A row that shows a message on its way, a held message or a task that is blocked (`@hands`) is listed whatever was decided, because the user has something to do there.
What an answer to a task's question says is of use only for that question.
Before each delivery `drop_outdated/1` in `Joseph.Sessions.Server` cancels the queued inputs that `Joseph.Needs.Decision.outdated/1` finds, which are those about an event before the task's last question (`input_cancelled` with the reason `question_changed`).
The row of the new question shows the words that were not sent (`unsent`).
With `whole: true` a decision is about several pull requests at once, and is taken only while its references are those of every pull request the action suits (`together/2`).
Without a decision, as from the message box or from a page drawn before there were any, these rules hold:
It refuses a button whose question has been settled, or was answered before and is open again, and a reply to a question of an earlier conversation that is no longer open.
A reply in the conversation in use is always taken: it settles the question if that is open and is otherwise a reply like any other.
A message with buttons that has no row, because it is older than the table, takes its button as before.
`Joseph.Reactions.choose/4` turns the refusal into `{:already_answered, emoji}`, or `:closed` for a question that was withdrawn, replaced or settled with its task.
The buttons in the conversation submit the question's reference too (`JosephWeb.ReactionComponents`), and are drawn again when the question opens again.
When an answer is lost, `project/2` opens the question again, unless Joseph has replaced or withdrawn it, or the task it was about has moved on or was archived.
One whose pull request has changed meanwhile is settled at the next look at GitHub.
`Joseph.Reactions.of/1` leaves such a choice out, and a button's idempotency key gets the number of lost answers appended (`key/1`), so that the next press is a new input and not the lost one again.
`closed/2` says how a question was settled without a button, for the conversation to draw its buttons grey, and `open_about?/1` holds a finished task back from the automatic archive ([workspaces.md](workspaces.md)).

Later is a date in `until`: a row with one is listed with `:later` and is outside `count/0`.
`notify_user`'s `later` (`at`, `task`, `when`) and `default` are checked by `later/4`, which `Joseph.Tasks.notify_user/6` calls, and are kept in the event's `later` (`until`, `task`, `when`, `default`), which `project/2` copies to `until`, `until_task`, `until_words` and `default`.
`when` and `default` are kept as they were written, on one line and without a leading "when" or "then": one of more than 200 characters is refused, never cut, and an empty one counts as not given.
`at` is read on the user's clock (`Joseph.Schedules.Zone.of_user/1`); without it `until` is 14 days on, and for a `default` seven days on, when the question lapses.
Nothing marks a row as due when its task ends or its pull request goes: one query in `check/2` finds the rows whose date has come, whose `until_task` has ended or whose `until_pr` has no open row, so a task that ends as the row is written is found all the same.
`Joseph.Needs.Watch` is a child of the application and runs `check/2` once a minute (`:needs_watch`, which is `nil` in tests and leaves the process out; they call `check/2` with a time and a function in place of `Joseph.Push.notify/2`): a row that is due is back in the list (`back_at`, which its age is counted from, with what it waited for cleared) with a push notification, or has lapsed (`settled_how` `lapsed`) when it has a `default`.
Each of the two is one `UPDATE … RETURNING` on the open rows, so a row the user answers in that moment is answered or lapsed and never both, and the notifications go last, because a push waits for a service outside.
Joseph is sent each question that lapsed (an input from `server`, key `needs-lapsed:` and the row's id), and a question lapses only when that input was queued.
With no conversation in use nothing lapses, and a row whose input could not be queued is opened again for the next look, where the same key keeps Joseph from being told twice.
`Joseph.Reactions.choose/4` answers `:lapsed` for a button of a question that has lapsed.
Once in seven days Joseph is sent the rows older than 14 days (`needs-old:`, found again in `inputs` by that key and the sender `server`, through the index on the two).
`now/2` is the row's Now button (`:ok`, or `:error` for a row that was not waiting), `needs_you/3` is the `needs_you` tool (`settled_how` `settled`), `room/3` is the limit of twelve, and `hand_over/1`, from `Joseph.Coordinator.create/0`, tells a new conversation of the open questions (`needs-open:`).
A move to Later or back, a lapse and a `settle` are written straight to the table and are in no log, so they broadcast `{:needs_changed, messages}` on the topic of `subscribe/0`, with the `{session_id, seq}` of each question that closed.
`closed/2` tells `JosephWeb.ConversationComponents.message/2` how an unanswered question closed, and the bubble then draws its buttons flat and grey (`reaction_options/1` with `closed`) with `#messages-<seq>-closed` under them, in the dashboard and in the history reader.
`Joseph.History.Masks` does not project `later`.

A pull request is a row of kind `pull_request`, which `project/2` writes for a task's `pr_recorded` event: the task as `session_id`, 0 as `seq` and the address as `title`, so a task has one, for the newest address it reported.
The address is kept as `Joseph.Workspaces.github_pull_request/1` gives it, without what follows the number, and only an address on github.com gets a row, whatever `GH_HOST` says, because `gh` would connect to any host it is given.
A pull request that several tasks reported has a row for each, and the rows with one `title` are one thing: `list/1` and Joseph's list show it once, `pull_requests/3` asks about it once, and `needs_you` and `now/2` change all of its rows (`same/1`).
A task that reports it afterwards has a new row, in the list, so the pull request is listed again.
`Joseph.Sessions.note_pull_request/1` looks for the pull request of a task that reported none, with `Joseph.Workspaces.pull_request/1`, before `Joseph.Tasks.fail_task/2` ends it and before `Joseph.Sessions.cancel/2` does, as `complete_task` does, because a session that has closed records no address.
A task that the server itself fails, as when its agent cannot be started again, is not asked about and has no row unless it reported the address.
`pull_requests/3` asks about each address with `Joseph.Workspaces.pull_request_review/1`, four at a time, and keeps the answer in `state` (`draft`, `pending`, `failed`, `passed`, `open`) and `head`, the full hash that GitHub gave in the same answer; `:merged` and `:closed` settle the rows (`settled_how` `merged`, `closed`), which makes the rows whose `until_pr` is one of its tasks due at the next `check/2`, and `:unknown` changes nothing.
`pull_request_review/1` gives `gh` the repository as `github.com/owner/name`, reads the first line of the answer that begins with `{`, and logs an answer it cannot read and returns `:unknown`, so a malformed answer never stops the watch.
A check that waits for an approval (`WAITING`) counts as neither running nor failed.
`Joseph.Needs.Watch` calls it after each `check/2`, so that a slow answer holds up no date, lapse or reminder, with `new: true` (only the rows with no `state` yet) except at every fifth look, so GitHub is asked about each pull request every five minutes and there is no timer or setting of its own.
A row GitHub never answers about has no `state` and is asked about every minute.
`check/2` itself asks about the pull requests in Later that are due (`due: true`) before it brings them back, and notifies only of the rows `list/1` then has outside Later, by the title they have there: a pull request that was merged meanwhile, and one a question covers, comes back unannounced.
One lookup is one GraphQL request that costs one point of the 5,000 an hour GitHub gives a signed-in user (measured from the response's `X-RateLimit-Used` on 27 December 2026), so an open pull request takes twelve an hour.
`list/1` leaves a pull request out until GitHub has answered with a state and a head commit and a task that reported it has ended, while a question stands for it, and while a decision about its commit holds.
A `draft` or `pending` row with no `until` is listed with `:later` and no date (`later.github`), and `check/2` sends no notification for a row that comes back in such a state.
`count/0` counts the rows of `list/1` that are not in Later.
`later/4` takes `pr`, a task with an open pull request row, kept as `until_pr`; `find/1` takes `p-` ids, so `needs_you` moves and settles a pull request's row as it does a question's, and `room/3`, the weekly reminder and `hand_over/1` read questions only.
The migration that adds `state` and `until_pr` also inserts a row for each task that is not archived and has such an address, one that is still going included, since no `pr_recorded` event will come for those: a task that ends with the address it has records none.
A task that was archived before the update and is brought back afterwards has no row.
A test gives `pull_requests/3` a function in place of GitHub, and `config :joseph, :gh` names a stand-in script for `pull_request_review/1`.

The buttons of a pull request and of a paused chain send Joseph a message in the user's name, and the server does nothing else.
`request/2` gives the words for `merge`, `fix`, `resume`, `end` and `carry_on`, or `:error` when the row does not have that action.
The words go out as the user's own, so they are made of the action, addresses, full hashes and IDs (`about/1`), and never of a task's name, which an agent chose.
The key is `needs:<action>:` and a hash of the references, so a second press is the same request and a press after the row came back is a new one. A key the browser chooses always begins `composed:`, so no page can make one that looks like it.
`Joseph.Needs.Decision.taken/1` gives what was decided about just this version: a row that was asked about has `requested` (the action, when it was taken, when it arrived and when it was lost), and a row whose last message was lost has `unsent`, with the words.
Once Joseph has been given it, a request to merge stops holding when the checks fail, and one to mend a pull request when they pass.
Another commit, pause, question or stop is another version, so its row is there at once and with no `requested`.
`check/2` broadcasts `{:needs_changed, []}` when the time to act on a decision has run out (`ran_out?/2`), since no event marks it.
`remark/2` puts a line before what the user typed in such a row that says what it is about.
It is a decision like a button's and holds as one, so "Do not merge this" and a later "Merge it" cannot both be on their way.

A question outlasts its conversation.
`Joseph.Reactions.choose/4` on a conversation that has ended (`choose_earlier/4`) and a reply from the row both go through `Joseph.Coordinator.send_message/2` with `reply_to` as a map (`session`, `message` and, for a button, `chosen`); `Joseph.Replies.resolve/2` accepts it only while `Joseph.Needs.open?/2` holds, and `send_message/2` answers `{:error, :question_settled}` otherwise.
The idempotency key of such a button is `reaction:<session>:<seq>`, and `admit/3` refuses a second tap anywhere.
The question the new conversation is given ends with the choices its buttons offered, each label masked (`choices/1` in `Joseph.Replies`), because that agent never saw the buttons.
`Joseph.Topics.project/1` does not file such a reply under the earlier message's topics, since they belong to another conversation.

The page's part is `JosephWeb.NeedsComponents`, described in [web-ui.md](web-ui.md#the-needs-you-group).
The tests are `test/joseph/needs_test.exs` and `test/joseph_web/live/dashboard_needs_test.exs`.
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
