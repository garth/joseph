# Topic filter: plan

*Status, 14 December 2026: phases 1, 2 and 4 are built. Phase 3 (the drift check and the quick guess) was built in PR #140 and removed on 13 December 2026 (PR #168), with the `view` filing of phase 2. Built since, outside the plan: `rename_topic` (PR #148), `move_messages` (PR #165), topic colours (PR #159) and the tag button in the conversation's toolbar. This is the record of the plan; notes marked "Since" say where the app has moved on. "Conversation topics" in the design spec and `Joseph.Topics` hold what the code does now.*

Garth's idea, 13 December 2026: one conversation with Joseph often carries several threads at once, and it gets hard to follow. Each message, the user's and Joseph's, is filed under one or more topics, and a picker in the conversation's toolbar filters the conversation to one topic. When the user writes something in a filtered view that seems to belong elsewhere, the app asks whether to clear the filter or switch to the other topic.

**Changed after phase 4, 13 December 2026.** Garth: "Messages should not be automatically classified based on the topic the user is viewing." So the `view` filing of phase 2, the quick guess (`classifier`) and the drift check of phase 3 are gone. A message from the user takes its topics from Joseph's answer (or a reaction, or `tag_messages` in the backfill), wherever it was sent; the `<joseph-topic>` line stays, as a hint for Joseph. In a topic view the user's own message shows at once and stays while nothing has filed it, and only messages filed under the topic appear, new ones included. Messages that arrive in other topics, or with none yet, put a dot on the topic button in place of a count, cleared by choosing their topic or All topics. A report on other work later in a long turn no longer takes the user's question with it into its topics. The sections below are the plan as it was, and `docs/design-spec.md` says what is built.

Garth's answer to the first draft of this plan: "topics do not need to be tracked or removed. Every message has one or more topics. The topic filter only shows topics in the current joseph session. when resetting the topics are cleared." And on backfill: "only the current conversation needs to be backfilled". This version follows those answers.

## What exists today

- Joseph's messages are `user_notified` events. `notify_user` takes `about` (task IDs, task names, repository or named-workspace names), and the server stores `projects` and `tasks` in the event (`Joseph.Projects.tags/2`), guessing from the turn when `about` is left out.
- The dashboard colours each message by project and filters the conversation by task (`?task=<id>`). That filter shows only Joseph's messages, because nothing ties the user's messages to a task.
- The user's messages are `input_queued` events from `user`. Events are append-only.
- A conversation is one of Joseph's sessions (`sessions.conversation`). A reset starts a new one, and a closed conversation takes no more events.
- `joseph-llm` runs on this machine: `llama-server` with Qwen3.5-4B (Q4_K_M) on `127.0.0.1:8782`, used by dictation's correction pass. A yes-or-no call with a JSON schema takes about 1 s. It shares one GPU queue with Whisper (`Joseph.Dictation.GPU`), unloads after 15 minutes idle and takes about 2 s to load again. It exists only where dictation's correction backend is `local`.

## Topics belong to one conversation

A topic is a name inside one conversation, the session of Joseph's in use. A reset starts a new session, so it starts with no topics, and nothing carries over. The picker shows only the topics of the conversation in use. Earlier conversations keep their topics as stored rows, since that is simplest, but nothing shows them yet.

There is no lifecycle: no archiving, no renaming or merging, no sweep. (Since: Joseph renames a topic, or merges it into another, with `rename_topic`, and moves messages between topics with `move_messages`. There is still no archiving and no sweep.) The only limits are sane caps: a name is 1 to 40 characters on one line, a message has three topics at most, and a conversation has 50 at most. A name in which `Joseph.Secrets.secret?/2` finds a secret is refused, so a token or a password cannot become a topic name. Names are matched without regard to case (`:string.casefold/1`), so "topic filter" and "Topic filter" are one topic, written as it was first written.

## Data

Three tables (migration `20261228090000`):

- `topics`: `id`, `session_id` (Joseph's session), `name`, `key` (the folded name), `inserted_at`; unique on `(session_id, key)`. The ID goes in the address (`?topic=12`).
- `message_topics`: `session_id`, `seq` (the message's event: an `input_queued` from the user or a `user_notified`), `topic_id`, `source`, `inserted_at`; unique on `(session_id, seq, topic_id)`.
- `task_topics`: `session_id` (the task), `name`, `key`, `inserted_at`; unique on `(session_id, key)`. A task keeps names, not topic IDs, because a task can outlive a reset; the names are looked up in the conversation in use when they are needed.

The first two are a projection of Joseph's log. Every event that files a message carries what it files in its payload, and the session server writes the rows in the same transaction as the event (`Joseph.Topics.project/1`, called from the server's `insert_event!` for Joseph's sessions). So a closed conversation, which takes no events, takes no topics either, and `Joseph.Topics.rebuild/1` can write a conversation's rows again from its log. The events:

- `user_notified`: `topics` (the names, as resolved) and `answers` (the `seq` of each user message the message answers).
- `reacted_to_user`: `topics` when the reaction files the message it is on.
- `input_queued` from the user: `topic` when it was sent in a topic view (phase 2).
- `topics_set`: the user's choice in the drift prompt, or Joseph's backfill (phases 3 and 4).

`source` says where a topic came from, strongest first: `user` (the user chose it), `joseph` (Joseph named it), then `view` (sent while that topic was the filter), `classifier` (the local model's guess) and `default`. A tag from a stronger source replaces the weaker tags on that message, and a weaker one never replaces a stronger. Tags of the same strength add up, to three: a message that answers two things can be filed under both.

## Every message has a topic

### Joseph's messages

`notify_user` takes `topics`, one to three names. Joseph is told to give them with every message, reusing names it has already used in the conversation (the result of each call, and `list_topics`, give the names as stored). A name it has not used before makes a new topic.

When `topics` is left out, the server fills it in: the topics of the tasks the message names, otherwise the topics of the user message it answers, otherwise "General". So every message of Joseph's has at least one.

### The user's messages

Garth, on the second draft: "message classification can be async, it doesn't harm to add the topic later when it takes time to classify". So a message from the user is shown at once and gains its topics moments later, and the web app redraws it when it does: a filtered view takes it in as soon as it is filed under that topic. Until then it is unfiled, and shows under All topics alone. None of this delays sending or drawing a message.

1. In a filtered view, the message is filed under the topic in view at once (`view`, phase 2). Joseph is told which topic the user was looking at, in a line the server adds to the body, as it adds the list of attachments.
2. Joseph's answer settles it. Each `user_notified` records `answers`: the user message that began the turn and those the user typed into the turn while it ran (`input_sent`). They are filed under the answer's topics (`joseph`), replacing a `view`, `classifier` or `default` guess. Joseph does nothing extra for this.
3. `react_to_user` takes `topics` too, for a turn whose whole answer is an emoji. Without it, a message that has no topic yet takes the topics of Joseph's latest message, or "General".
4. The local model's quick guess (`classifier`, phase 3) files a message sent under All topics before Joseph answers, and feeds the drift check.

5. When nothing has filed a message two minutes after it was sent (Joseph is busy, or its agent failed), `Joseph.Topics.Settle` files it under General (`default`), with a `topics_set` event. It runs every 30 seconds and looks back an hour, so older messages are left for the backfill. Joseph's answer, when it comes, replaces General.

Joseph's answer is what counts. Joseph already reads every message with the whole context, so filing the question with its answer costs a few tokens. The 4B model knows only the topic names and the message, and is absent on a host without dictation. A call to Claude from the server was ruled out: the server has no API key, and `claude -p --model haiku` takes several seconds to start and spends plan usage on every message.

### Tasks

`start_task` takes `topics`. Without it, a task takes the topics of the user messages the turn answers. A `notify_user` that names a task with no topics gives the task the message's topics. A later message about the task, with no `topics` of its own, takes the task's.

Topics and projects are separate, and no topic is made for a repository. Messages and tasks were coloured by project when this plan was written; they are coloured by topic now (see "Colours" under Conversation topics in the design spec).

## The picker and the filter (phase 2)

- In the conversation's toolbar (`#conversation-top`), just before the status. A button that shows the multiple-tags icon for All topics, or the tag and the topic's name, opens a list: All topics, then this conversation's topics, most recent first, each with its count of messages. A topic that has had new messages while another was in view has a dot.
- `?topic=<id>` in the address, with patch navigation, kept together with the page, `archived` and `search` by `tasks_path`. (Since: the task list has groups in place of `archived`, and the address has `collapsed` and `expanded`.) An ID that names no topic of the conversation in use is dropped. A reset clears the filter.
- Under a topic the conversation shows the user's messages and Joseph's filed under it, the reactions on them, and the compaction markers. A message under two topics shows under each.
- Joseph's answer to a message sent in the view stays in the view even when Joseph filed it elsewhere, with a line that says where ("Filed under Fitness"), because hiding the answer to what you just asked is confusing. The drift prompt then offers the switch. (Since: removed with the drift check. A topic view shows only what is filed under it, and the user's own message while nothing has filed it.)
- New messages under other topics are counted on the picker button. (Since: a dot on the button and beside each topic with news, in place of a count.)
- The task filter and the topic filter are one or the other: choosing a task clears the topic and choosing a topic clears the task.
- Empty state: "No messages about *name* yet", with a button back to All topics.
- Phone (since replaced: the button is the same at every width, the multiple-tags icon for All topics and a solid tag with the topic's name for a topic, with no strip under the header; commit e877162): below `sm` the button is a funnel icon alone (filled while a topic is chosen), with the name in its `aria-label`, since a name cut to three letters said nothing; a bar under the header names the topic, opens the list and clears the filter. The list opened as a sheet from the bottom over a scrim; it now drops down under the button at every width, as a select list does.
- Accessibility: `aria-haspopup="listbox"` and `aria-expanded` on the button; a listbox with `aria-selected`, arrow keys, Home, End and type-ahead; Esc closes it and the focus goes back to the button. A change of filter is read out in `#conversation-filter-status`.

## Drift check (phase 3; removed, 13 December 2026)

*Built in PR #140 and taken out again in PR #168, after Garth's "Messages should not be automatically classified based on the topic the user is viewing." Nothing reads `JOSEPH_TOPIC_CLASSIFIER` now, and nothing files as `view` or `classifier`. The section is kept as the record of what was tried.*

The message is sent at once, filed under the topic in view. Two signals can say it belongs elsewhere:

1. A quick check straight after the send. With the local model (`JOSEPH_LLM_URL` set), the server asks it, through the GPU queue at the priority of dictation's checks, to choose among the conversation's topic names (an enum in the JSON schema), `same` or `other`, with `sure` true or false. The prompt holds the names, the topic in view, its last two messages and the new message, and never leaves the machine. Without the model, a word match does the same more crudely: another topic's name, or a task's, in the message. Skipped for fewer than four words.
2. Joseph's answer filing the message under topics that leave out the one in view. This is the reliable signal.

Both arrive after the message is on the screen, the quick check within a few seconds and Joseph's answer whenever it comes, so the prompt is attached to the message and can appear late; it never holds up sending. When either fires, a small prompt appears above the message box (as built; the first draft had it under the message, which a stream of messages cannot redraw cheaply): "This sounds like **Garth's calendar**. [Switch to Garth's calendar] [Show all topics] [Keep here]" (or "This doesn't sound like *name*" with the last two). Switch files the message under that topic (`user`, a `topics_set` event) and changes the filter; Keep here files it under the topic in view. It is announced in a status region and does not take the focus. One prompt per message at most and one on screen at a time; the quick check speaks only when the model says `sure` or the match is exact; Keep here quiets the check in that view for 30 minutes on that page; the prompt goes when the user sends again or changes the filter.

`JOSEPH_TOPIC_CLASSIFIER`: `local`, `words` or `off`; `local` when `JOSEPH_LLM_URL` is set and `words` otherwise.

## Backfill (phase 4, as built; Garth: "only the current conversation needs to be backfilled")

The conversation in use only. Phase 4 first had a button in the picker, "Sort this conversation into topics". Garth then asked for it to happen on its own, and the button is gone: the server sends Joseph a `topic_backfill` input when Joseph is idle with nothing queued, the conversation has been quiet for two minutes, no batch went in the last fifteen, and ten unsorted messages wait (or any do after half an hour of quiet). Unsorted means no `joseph`, `user` or `view` filing among the last 200 messages (since: `joseph` or `user` alone, `settled_sources/0`); a message younger than the grace period, or sent in an earlier batch, is left out. One batch of the newest 50 at a time, each as its `seq`, who wrote it and the first 200 characters of its masked copy (`Joseph.History.Masks`; a message not yet masked is sent as `[not yet checked for secrets]`). Joseph answers with `tag_messages` (seq to topic names), written as `topics_set` events, and says nothing to the user. About 4,000 to 5,000 tokens a batch. Messages naming tasks that have topics are filed from those first, without Joseph.

Why messages were left unsorted: a `notify_user` with no topics and nothing to take them from was filed under General as Joseph's own choice, and its answers with it, which the backfill then treated as settled and which moved a message out of the view it was sent in; the user's messages Joseph never answered with `notify_user` (a task started with nothing said, a message typed in after Joseph's last message of a turn) got General from `settle/1`; and conversations from before topics. A worked-out topic now carries its real source (`topics_source`: `joseph` for a task's topics, the answers' own for theirs, `default` for General).

## Joseph's instructions

A section beside the one on projects (`Joseph.Coordinator`): a topic is a broad area of the user's work or life that they would want to read on its own (Joseph web app, Fitness, Mail and calendar), clearly wider than a task and reused across many tasks, since the task filter already gives each task (Garth, after topics came out one per task, such as "Toolbar model label"). Give `notify_user` one to three `topics` with every message, reusing the names already used in this conversation as they are written; make a new one only for a genuinely new area, named as the user would name it in one to four words and sentence case. Topics start afresh with each conversation. The user sees the names in the header, so keep secrets and other people's personal details out of them. The user's message takes the topics of your answer. When an emoji is the whole answer, give `react_to_user` its `topics`. Give `start_task` the topics of the work.

## Privacy

Topic names are text the user sees and the server stores, refused when `Joseph.Secrets.secret?/2` finds a secret in them. They are written only by Joseph or the user, never taken from a task's output. The local model's prompt never leaves the machine. Topic names do not go into push notifications.

## Phases

One pull request each against `master`, stacked while they wait for review.

1. Built (PR #133). The server side: the migration, `Joseph.Topics` (resolve, caps, secret check, projection, rebuild, counts, the General fallback after two minutes), `topics` on `notify_user`, `react_to_user` and `start_task`, `answers` on `user_notified`, task topics, `list_topics`, Joseph's instructions, the design spec. Done when a message gets the topics named, or the fallbacks, and always one; the user messages it answers get them too, replacing weaker guesses; caps and the redaction check refuse with clear errors and nothing sent; a closed conversation takes no topics; rebuild gives the same rows; tests for each and `mix precommit` passes.
2. Built (PR #139), with the `view` filing since removed. The picker and the filter, with `view` filing at send and the line telling Joseph the topic in view. Done when choosing a topic shows only its messages, from both sides, through a reload; a message sent in the view appears in it; messages elsewhere count on the button; keyboard and screen reader as above; screenshots in light and dark on desktop and phone.
3. Built (PR #140), then removed (PR #168). The drift check, with the word match and the local model. Done when a message Joseph files elsewhere gets the prompt once; the three choices do what they say; Keep here quiets the view; a model that is down or slow (over 5 s) leaves the word match.
4. Built (PR #141, made automatic in PR #149). Backfill of the conversation in use. Done when the server files only unsorted messages, in batches, on its own and only while Joseph is idle, and nothing outside the conversation in use.

## Decided

1. Topics belong to the conversation in use; a reset clears them (Garth).
2. Joseph's answer decides; the local model gives only the quick guess and the drift check. (Since: no quick guess and no drift check.)
3. Joseph's answer to a message sent in a topic view stays visible there, with a chip. (Since: reversed. A view shows only what is filed under its topic.)
4. The task filter and the topic filter are one or the other.
5. Backfill of the conversation in use through Joseph, automatic (Garth: only the current conversation; first a button, then "shouldn't be needed").
6. Every message has a topic; "General" is the default, and there is no "Other" entry (Garth).
