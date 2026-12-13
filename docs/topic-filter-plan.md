# Topic filter: plan

Garth's idea, 13 December 2026: one conversation with Joseph often carries several threads at once, and it gets hard to follow. Each message, the user's and Joseph's, is filed under one or more topics, and a picker beside the Joseph icon in the header filters the conversation to one topic. When the user writes something in a filtered view that seems to belong elsewhere, the app asks whether to clear the filter or switch to the other topic.

This plan covers the data, how messages get their topics, keeping the list of topics tidy, the picker, the drift check, backfill, Joseph's instructions, and the pull requests to build it in.

## What exists today

- Joseph's messages are `user_notified` events. `notify_user` takes `about` (task IDs, task names, repository or named-workspace names), and the server stores `projects` and `tasks` in the event (`Joseph.Projects.tags/2`), guessing from the turn when `about` is left out.
- The dashboard colours each message by project and filters the conversation by task (`?task=<id>`). That filter shows only Joseph's messages, because nothing ties the user's messages to a task.
- The user's messages are `input_queued` events from `user`. Events are append-only.
- A conversation is one of Joseph's sessions (`sessions.conversation`). A reset starts a new one, and a closed conversation takes no more events.
- The dashboard reads the whole log of the conversation in use (`load_coordinator/2`) and filters it in `shown?/2`.
- `joseph-llm` runs on this machine: `llama-server` with Qwen3.5-4B (Q4_K_M) on `127.0.0.1:8782`, used by dictation's correction pass. A yes-or-no call with a JSON schema takes about 1 s. It shares one GPU queue with Whisper (`Joseph.Dictation.GPU`), unloads after 15 minutes idle and takes about 2 s to load again. On this Radeon it can fall into NaN output after many requests, and the server restarts it through `JOSEPH_LLM_RESTART_FILE`. It exists only where dictation's correction backend is `local`.

## Data model

I recommend topics that are global, shared by every conversation, not one set per conversation. Garth resets often, and a thread such as "Topic filter" or "Garth's calendar" outlives a reset. Global topics let Joseph keep using the same names, and later let History filter by topic across conversations. The picker on the dashboard still counts only the conversation in use.

Three tables (migration `20261228090000` or later):

`topics`

| Column | Notes |
| --- | --- |
| `id` | integer primary key, used in the address (`?topic=12`) |
| `name` | 1 to 40 characters, one line; unique without regard to case among topics that are not merged |
| `project` | optional: a repository or named workspace, for the colour dot in the picker |
| `status` | `active` or `archived` |
| `merged_into_id` | set when the topic was merged into another; its name then works as an alias |
| `created_by` | `joseph`, `user` or `server` |
| `created_at`, `updated_at`, `last_used_at` | UTC |

`message_topics`: which message is under which topic.

| Column | Notes |
| --- | --- |
| `session_id`, `seq` | the message's event in Joseph's session (an `input_queued` from the user or a `user_notified`) |
| `topic_id` | |
| `source` | `joseph` (named by Joseph), `view` (sent while that topic was the filter), `inferred` (from the tasks a message names or the message it answers), `classifier` (the local model), `user` (chosen in the drift prompt or by hand) |
| `inserted_at` | |

Primary key `(session_id, seq, topic_id)`, with an index on `(topic_id, session_id)`. A message has three topics at most.

`session_topics`: the topics of a task, `(session_id, topic_id, source)`, so that a message naming a task can take that task's topics.

Why a table and not the event's payload: the user's messages get their topics after their event is written (from Joseph's answer, the classifier or the user's choice), and topics are renamed and merged, so the link has to be by ID and has to change. The `user_notified` payload also records the topic IDs Joseph gave at the time, so the log keeps what was said. Changes are broadcast on a `topics` PubSub topic so the dashboard redraws the messages and the picker's counts.

Sources have an order of trust: `user` beats `joseph`, which beats `classifier`, `inferred` and `view`. A tag from a stronger source replaces the weaker tags on that message; a weaker one never replaces a stronger.

## How messages get topics

### Joseph's messages

`notify_user` gets a `topics` parameter: a list of one to three names. The server matches each name to an active or archived topic without regard to case (an archived topic used again becomes active), follows `merged_into_id` for a merged name, and creates a new topic for a name it does not know, within the limits below. The result returns the topics with their IDs and says which were new.

When `topics` is left out, the server works them out, as it does for `about` today: the topics of the tasks the message names, otherwise the topics of the user message the turn answers. A message with neither has no topic and shows only under All topics.

`react_to_user` gets an optional `topics` too. A reaction has no topics of its own, since it is drawn on the user's message, so its `topics` file that message, for a turn whose whole answer is an emoji.

### The user's messages

Three steps, cheapest first. None of them delays sending.

1. In a filtered view, the message is filed under the topic in view at once (`view`). The user chose to write in that thread, and this is right most of the time.
2. Joseph's answer settles it. Every `user_notified` records `reply_to`, the `seq` of the user message that began the turn (the turn start that `said_enough?/1` already finds). When Joseph gives `topics`, the server files the user message it answers under them as well (`joseph`), replacing a `view`, `inferred` or `classifier` guess, and so are messages the user typed into that turn while it ran (`input_sent`) that have no stronger topic yet. Joseph does nothing extra for this.
3. Optionally, the local model gives a quick guess (`classifier`), so that a message sent under All topics appears under a topic before Joseph answers, and so that the drift check has something to go on. Its design is under Drift check.

I recommend Joseph's answer as the classification that counts, and the local model only for the quick guess. Joseph already reads every message with the whole context and names the topics of its own answer anyway, so filing the question with the answer costs a few tokens and nothing more. The 4B model knows only the topic names and the message, and it is absent on a host without dictation. A call to Claude from the server was ruled out: the server has no API key, and `claude -p --model haiku` takes several seconds to start and spends plan usage on every message.

### Tasks and their reports

`start_task` gets an optional `topics`. Without it, a task takes the topics of the user message the turn answers (`inferred`). Reports from tasks are not shown in the conversation; Joseph passes them on with `notify_user`, whose `about` names the task, so the message takes the task's topics when Joseph gives none. The task card can show its topics as small chips later; filtering the task list by topic is left for later.

## Keeping the topics tidy

- Joseph creates topics freely as it names them, within limits: a name of 1 to 40 characters on one line, three topics on a message, ten new topics in an hour and 200 active topics in all. A name over a limit is refused with an error that tells Joseph to use an existing one.
- A name that `Joseph.Transcript.redact/1` changes is refused, as memory and widgets already do, so a token or password cannot become a topic name.
- Joseph's instructions list the active topics (the 30 used most recently, with the date each was last used and its count), and a `list_topics` tool gives the rest. Names are matched without regard to case, so "topic filter" and "Topic filter" are one topic.
- Topics with no message for 30 days are archived by the hourly sweep. They leave the picker's main list and come back as soon as they are used again.
- The user can rename, merge and archive topics from the picker's "Manage topics" view. Merging moves every link to the target and keeps the old name as an alias, so Joseph's habit of the old name still lands in the right place. Joseph gets `update_topic` (rename, merge, archive) for when the user asks it to tidy up.
- Topics and projects: a topic may name a project, which gives it that project's colour dot in the picker. The server does not create a topic for each repository, because a topic is narrower than a project (the `joseph` repository alone has had dozens of threads). Joseph is told to name the project when a topic is about one. A message keeps its project colour bar whatever its topics.

## The picker and the filter

- Where: beside the Joseph icon in the header (`#nav-home` in `Layouts.app/1`), shown on the dashboard alone. `Layouts.app/1` gets a slot for it so that no other page has it. It is a button that shows "All topics" or the topic's name, with a chevron, and opens a list.
- The list: All topics first, then the topics with messages in this conversation, most recent first, each with its colour dot and its count of messages here. A topic that has had new messages since the user last looked at it (while another view was on) has a dot. Below them, under "Earlier topics", up to ten topics used in earlier conversations; choosing one shows an empty state that says the earlier messages are in History. At the foot: Manage topics.
- The filter: `?topic=<id>` in the address with patch navigation, kept together with the page, `archived` and `search` by `tasks_path`, which gains the topic. A topic that does not exist, or a merged one, is replaced by its target or dropped from the address. Under a topic the conversation shows the user's messages and Joseph's messages filed under it, the reactions on them, and the compaction markers. A message under two topics shows under each.
- Joseph's answer to a message sent in the view stays in the view even when Joseph filed it elsewhere, with its topic shown as a chip on it, because hiding the answer to what you just asked is confusing. The drift prompt then offers the switch (below).
- New messages under other topics are counted on the picker button, as hidden messages are on the task filter's clear control today.
- The task filter and the topic filter are one or the other: choosing a task clears the topic, and choosing a topic clears the task. While a task filter is on, the picker button says so ("Task: name") and its first choice clears it.
- Empty state: "No messages about *name* yet" with a button back to All topics, in the style of `#messages-empty-filtered`.
- Phone: the header has room for a short pill. Below `sm` the button shows the topic's name cut to about 7rem; below 21rem, where the meters already drop their labels, it shows only a funnel icon (with a dot while a topic is chosen), and the name is in its `aria-label`. The list opens as a bottom sheet over the scrim, like the task sheet.
- Accessibility: the button has `aria-haspopup="listbox"` and `aria-expanded`; the list is a listbox with `aria-selected`, arrow keys, Home, End and type-ahead; Esc closes it and the focus goes back to the button. A change of filter is read out in `#conversation-filter-status` ("Showing 14 messages about Topic filter."). The colour dot never carries meaning alone: the name is always there.

## Drift check

When the user sends a message while a topic is the filter, the message goes at once, filed under that topic. Then two signals can say it belongs elsewhere:

1. The quick check, on the server, straight after the send. With the local model (`JOSEPH_LLM_URL` set), the server asks it, through the GPU queue at the same priority as dictation's checks, to choose among the active topics' names (an enum in the JSON schema), `same` or `other`, with `sure` true or false. The prompt holds the topic names, the topic in view, the last two messages in it and the new message, all of it on this machine. Without the model, a word match does the same job more crudely: a topic name, a task name or a repository name in the message that is not the one in view. The check is skipped for a message of fewer than four words and for a reaction.
2. Joseph's answer. When the reply files the user's message under topics that do not include the one in view, the message has drifted, and this signal is the reliable one.

When either signal says the message belongs elsewhere, a small prompt appears under the user's message, inside the conversation:

> This sounds like **Garth's calendar**. [Switch to Garth's calendar] [Show all topics] [Keep here]

For "a new topic" it says "This doesn't sound like Topic filter" and offers Show all topics and Keep here. Switch files the message under that topic (`user`) and changes the filter; Show all clears the filter; Keep here files it under the topic in view (`user`). The prompt is announced in a status region and does not take the focus.

To keep it from nagging: one prompt per message at most, and only one on screen at a time (a newer one replaces it); the quick check speaks only when the model says `sure` or the word match is exact; Keep here quiets the check in that view for 30 minutes on that device; the prompt goes away when the user sends the next message or changes the filter.

## Backfill

Optional and bounded. The deterministic part runs at deploy: once tasks have topics, Joseph's messages that name tasks take those tasks' topics. That does nothing for today's conversation, since no task has a topic yet, so the useful part is a button under Manage topics: "Sort this conversation into topics". It sends Joseph a `topic_backfill` input holding the last 200 messages of the conversation in use, each as its `seq`, who wrote it and its first 200 characters, masked with `redact/1`, in batches of 50. Joseph answers with a `tag_messages` tool (seq to topic names), which files only messages that have no `joseph` or `user` topic. A batch is roughly 4,000 to 5,000 tokens, so 200 messages cost Joseph about 20,000. Earlier conversations are not backfilled.

## Joseph's instructions

A new section, `Joseph.Coordinator.topics/0`, beside the one on projects:

- A topic is a thread of the conversation that the user would want to read on its own: a piece of work, a question, an errand. It is narrower than a project and can be wider than one task.
- Give `notify_user` one to three `topics` with every message. Use an existing name, written as listed. Make a new topic only when the user starts something new, named as they would name it, in two to four words and sentence case.
- The user sees topic names in the header. Keep secrets and other people's personal details out of them.
- The user's message takes the topics of your answer, so you need do nothing more for it. When an emoji is your whole answer, give `react_to_user` its `topics`.
- Give `start_task` the topics of the work, or it takes those of the message you are answering.
- The current list of active topics follows, written by the server.

The tool descriptions of `notify_user`, `react_to_user`, `start_task`, `list_topics`, `update_topic` and `tag_messages` repeat what each needs.

## Privacy

Topic names are text the user sees and the server stores. They are refused when `redact/1` would change them. They go into Joseph's instructions, which are trusted, so a topic name is written only by Joseph or by the user, never from a task's output or a report. The history tools mask them like project names. The local model's prompt never leaves the machine. Topic names do not go into push notifications.

## Phases

Each phase is one pull request against `master`, stacked on the one before while it waits for review.

### 1. Topics on the server

Migration, `Joseph.Topics` (resolve, create, tag, merge, archive, counts, limits, redaction check, PubSub), `topics` on `notify_user`, `react_to_user` and `start_task`, `reply_to` on `user_notified`, filing the answered user message, task inheritance, `list_topics`, Joseph's instructions, and the design spec. No UI yet.

Done when: a `notify_user` with topics creates or reuses them case-insensitively and files the message; the user message it answers gets the same topics; one left out takes the topics of the named tasks or the answered message; the limits and the redaction check refuse with clear errors; a closed conversation's agent cannot file anything; tests cover each, and `mix precommit` passes.

### 2. The picker and the filter

The header slot and picker, `?topic=` on the dashboard, `view` filing at send, counts and unread dots, the answer-stays-visible rule, the one-or-the-other rule with the task filter, empty states, the phone sheet, the address kept by `tasks_path`, and screenshots in light and dark on desktop and phone.

Done when: choosing a topic shows only its messages, from both sides, and survives a reload; a message sent in the view appears in it and is filed there; a new message elsewhere counts on the button; keyboard and screen reader behaviour as above; LiveView tests by element id; screenshots attached.

### 3. Drift check

The prompt, its three choices, the quiet rules, Joseph's answer as a signal, the word match, and the local model as the quick check (`Joseph.Topics.Classifier`, `JOSEPH_TOPIC_CLASSIFIER` = `local`, `words` or `off`, defaulting to `local` when `JOSEPH_LLM_URL` is set and `words` otherwise), with `Req.Test` stubs in tests and a small tagged test against the real `llama-server`.

Done when: a message that Joseph files elsewhere gets the prompt once; Switch, Show all and Keep here do what they say; Keep here quiets the view for 30 minutes; no prompt under four words; a model that is down or slow (over 5 s) leaves only the word match.

### 4. Tidying and backfill

Manage topics (rename, merge, archive, restore), `update_topic` for Joseph, the 30-day archive sweep, and the backfill button with `tag_messages`.

Done when: a merge moves every message and the old name still resolves; an archived topic leaves the picker and returns on use; the backfill files only untagged messages, in batches, from the conversation in use.

Later, not planned here: topic chips and the filter on `/history/<number>`, filtering the task list by topic, and topics in search.

## Decisions for Garth

1. Global topics shared across conversations (recommended), or a fresh set for each conversation?
2. Joseph's answer as the classification that counts, with the local model only for a quick guess and the drift check (recommended), or the local model as the main classifier?
3. Joseph's answer to a message sent in a topic view stays visible there even when filed elsewhere (recommended), or the filter is strict?
4. The task filter and the topic filter as one or the other (recommended), or combined?
5. Backfill of today's conversation by Joseph through a button (about 20,000 tokens for 200 messages), or none?
6. Untagged messages only under All topics (recommended), or an "Other" entry in the picker?
