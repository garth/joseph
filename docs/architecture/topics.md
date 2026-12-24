# Topics

The topics of a conversation: filing, the picker and the topic view, the backfill, and colours.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

The plan, kept as a record, is [topic-filter-plan.md](../topic-filter-plan.md).

## Topics: `Joseph.Topics`

### Topics, sources and filing

`Joseph.Topics`: the topics of a conversation with Joseph (phase 1 of `docs/topic-filter-plan.md`; the picker and backfill are later phases, and the drift check and quick guess of phase 3 were taken out again).
A topic is a name inside one of Joseph's sessions (`topics`, unique by `key/1`, the name folded with `:string.casefold/1`), so a reset starts with none.
No lifecycle: caps only (40 characters, 3 a message, 50 a conversation) and `normalise/1` refuses a name in which `Joseph.Secrets.secret?/2` finds a secret. That check uses the rules of the day the name was written, so since the review of PR #172 names are masked again with today's rules wherever an agent is given them: the topic tools' results (`list_topics`, `tag_messages`, `move_messages`, `rename_topic`), the topics a refusal lists, and the backfill's list, which leaves out a name that holds a secret.
`notify_user`, `react_to_user` and `start_task` take `topics`; `Joseph.Topics.for_notify/3` fills them in when left out (the tasks' topics, then the answered user messages', then `default/0`, General, each with its source), and the server's `relay_reply` uses it too, so every message of Joseph's has one.
Each `user_notified` holds `topics` and `answers` (`answered/1`: the turn's user messages, or of those the ones that came after Joseph's previous message), and the user messages it answers are filed under its topics.
`message_topics` rows are a projection: the session server's `insert_event!` calls `Joseph.Topics.project/1` for every event of a session of kind `coordinator`, in the same transaction, and `rebuild/1` replays a log.
Sources rank `default` < `reply` < `classifier` < `view` < `joseph` < `user` (`rank/1`): stronger replaces weaker, equal adds up to the cap.
Nothing files as `view` or `classifier` now (Garth: messages are never classified by the topic in view, and there is no quick guess); they stay for older events' `topics_source`, and the migration `20261231090000` dropped those rows on the user's messages.
Topics come only from Joseph (`notify_user`, `react_to_user`, `tag_messages`, `move_messages`), from tasks and from the backfill.
`rename/3` is Joseph's `rename_topic` tool: a `topic_renamed` event, which merges the two when the new name is another topic's (a message filed under both keeps one link, with the stronger source).
`move/3` is `move_messages`: one `topics_moved` event that replaces the topics of up to `move_limit/0` (50) messages, whoever filed them, and files them as Joseph's; a `seq` that is not a message of the conversation or a name that is not allowed refuses the whole call.
A `notify_user` with topics of its own or its tasks' answers only the user's messages that reached the agent since Joseph's previous message (`turn_answers/1`), so a later report in a long turn does not refile an answered question; one with neither still answers the whole turn.
`Joseph.Topics.Settle` files a user message nothing filed within `grace/0` (two minutes; `:topic_grace`) under General with a `topics_set` event, every `:topic_settle_check` ms (`nil` in tests, which call `settle/1`).
`task_topics` keeps a task's topics by name.
`list_topics` is Joseph's tool.
A message the user sends in a topic view carries `topic` (`Joseph.Coordinator.send_message/2` meta, `Joseph.Topics.prepare/1` after `Attachments.prepare/1` in `Sessions.send_input/2`, which adds a `<joseph-topic>` line to the body and escapes any in the text; `Topics.payload/2` in the server's `queue_input!`).
The line is a hint for Joseph's agent alone and files nothing.

### The picker and the topic view

The dashboard's picker is `topic_button/1`, in the conversation's toolbar (`#conversation-top`) just before the status, and `topic_panel/1` fixed outside the header, a drop-down under the button at every width with no sheet or scrim on a phone (the `TopicPicker` hook, which writes `--topics-top`, `--topics-left` and `--topics-max-height` on the panel from the toolbar, the header's side padding and the visual viewport, `assets/js/topic_picker.js`, tested in `assets/test/topic_picker.test.mjs`; its JS commands open and close it so a redraw keeps it open, and LiveView applies their classes a frame later, so the hook waits two frames before it focuses); `?topic=<id>` is `{:topic, id}` in `tasks_path/4` and `conv_filter/1`, one or the other with `?task=`.
`shown?/3` takes the view and `pinned` (the user's messages sent in the view, shown there only while they have no topic, so the user sees what they typed; the view shows nothing else that is not filed under it); `refile/3` and `redraw/2` take a message in or out as it is filed, and read the conversation again when one must go before the last shown.
The button is the one control at every width (no separate phone strip): the multiple-tags icon (`app-tags`, Lucide's, in `assets/icons/`, made into a class by `assets/vendor/app_icons.js` and drawn by `<.icon name="app-tags">`) for All topics, alone, and the solid tag with the topic's name, truncated, for a topic.
`run.sh topics` in `dev/screenshots` photographs it and checks the focus, Escape, a click outside, that the open list sits under the button inside the window (at 390 and 320 pixels, on its side and after a scroll), the options' height and the header at 320 pixels; the seed calls `Topics.rebuild/1` because it writes events straight to the log.
The picker's button is `#topic-picker-toggle`, in the conversation's toolbar just before the status.

In a topic view a message that arrives and is not shown is unseen (`unseen`, seq to topic ids, per page and only while a topic is in view; `add_message/2`, `refiled_unseen/3`, `seen_in/2`): it puts `#topic-picker-unseen` on the button, with "new messages in other topics" in its `aria-label`, and `#topic-option-<id>-news[data-news=true]` on its topics; choosing one of them clears its messages, All topics or a task clears all, and an unfiled one stays until filed.
`run.sh topics` gives Joseph's session a mock terminal, because a send fails a session whose agent is not there.

### Backfill

Backfill (phase 4), automatic, with no button: `Joseph.Topics.AutoBackfill` calls `Joseph.Topics.Backfill.run/1` every minute (`config :joseph, :topic_backfill`, `check: nil` in tests, which call `run/1` with a later `now`); `due/2` sends one batch only when Joseph is `idle` with no outstanding input, the log has been quiet for `:quiet`, no batch went within `:every` (found by the inputs' `topic_backfill:` idempotency keys) and `:min_messages` wait (any after `:flush_after`).
Unsorted is no `joseph` or `user` filing (`settled_sources/0`) among the last 200 messages, older than `grace/0` and in no earlier batch.
It files Joseph's messages by their tasks' topics and sends the newest 50 of the rest as a `topic_backfill` input, each text from its masked copy (`Masks.swap/1`, so one not yet masked goes as the placeholder), and `tag/2` is Joseph's `tag_messages` tool.
The session server's `said_enough?/1` counts a turn begun by a batch as answered (`Backfill.backfill_body?/1`), so its closing text is not relayed.
`for_notify/3` returns the source of worked-out topics (`topics_source` on `user_notified`: `joseph` from tasks, the answers' strongest, `default` for General), and `project/1` files with it, so a default never counts as Joseph's.
A tool's `required` arguments must be strings (`check_required/2`), so `tag_messages` checks its list itself.

## Topic colours

Topic colours: each topic has `colour` (1 to `Joseph.Topics.palette/0`, 12, or `nil` for General) in its `topics` row, given by `topic_id!/2` in the projection when it makes the topic: `new_colour/2`, the colour the fewest of the conversation's topics have, the lowest on a tie, so the first twelve differ and one a merge freed is used first.
It depends only on the projected rows, so `rebuild/1` gives the same colours with no event of its own (there is deliberately no `topic_coloured` event: the projection cannot append events, and the order of the log already decides it).
A rename keeps the colour, a merge keeps the target's, a topic renamed from General gets one and one renamed to General loses its (`renamed_colour/3`).
The migration `20261230090000` numbered the older topics in creation order.
`Topics.colour/1` is a message's or task's colour, its first topic that has one, and the tags of a message and a task are written a microsecond apart (`insert_tags/5`, `tag_task/2`) so that `of_messages/2` and `of_tasks/2` give them back in the order named.
`of_tasks/2` looks a task's names up in the conversation in use (the dashboard, the session page, permission cards).
The colours are `--topic-1` to `--topic-12` in `assets/css/app.css`, both themes, each at least 3 to 1 against a message and a card, and `--topic-none` grey.
The `topic-bar` class draws the left edge of a task card, the task filter's bar, a permission card and a session's header, with `topic-bar-end` the right edge of Joseph's message, and with `topic-bar-on-accent` the left edge of the user's (over the accent gradient, with a hairline of `--glass-accent-ink`; a user's message with no colour has no edge), from `--topic-bar`, which `topic_bar_style/1` sets inline; every bar is `--topic-bar-width` wide.
`topic_tag/1` is a name with a `.topic-dot`: above Joseph's messages outside a topic view (`labels`, from the dashboard's `for_view/2`), on task cards (`#<card id>-topics`) and the session page (`#session-topics`); the picker's options have `#topic-option-<id>-colour` and the toolbar button's tag (`#topic-picker-icon`) takes the colour of the topic in view.
The dashboard keeps `card_topics` and, after every event in `@topic_events`, `recolour_tasks/1` draws again the cards whose topics changed, the filter's bar and the permission requests; a `topic_renamed` reads the conversation again.
The History page draws no topic colours.
`run.sh topic-colours` in `dev/screenshots` photographs them.
Joseph's messages have a smaller corner at the bottom left (`rounded-bl-md`), as the user's have at the bottom right.
A message from Joseph also has a 1px outline (`ring-rim`, the `--glass-line` token), because its fill (`bg-solid`) is close to the panel's.
