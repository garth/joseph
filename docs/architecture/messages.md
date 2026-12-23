# Messages between tasks

How tasks that Joseph has linked send each other messages: `Joseph.Messages` and its schemas, the tools in `Joseph.MCP.MessageTools`, what `Joseph.Sessions.Server` does with a peer message, and `Joseph.Messages.Watch`. The design and the reasons for it are in [Messaging and scheduling](../design-spec.md#messaging-and-scheduling) and the plan, `docs/inter-session-messaging-plan.md`. Phase 1 of the plan is built; what the code does differently from the plan is at the end of this note.

## Tables

The migration `priv/repo/migrations/20270112090000_create_messaging.exs` makes three tables, and `priv/repo/migrations/20270113090000_messages_undelivered_reported.exs` adds `messages.undelivered_reported_at` and an index on `messages (link_id, id)` for the counts over a link.

- `session_links` (`Joseph.Messages.Link`): the two tasks (`a_id`, `b_id`), the purpose, each task's workspace as it was at the grant (`a_workspace_type`, `a_repo`, `a_branch`, `a_lane`, and the same for `b`), who granted it and the rule, and `ended_at` with `ended_reason`. A partial unique index allows one open link for a pair. `Link.workspace/2` gives one side's recorded workspace and `Link.peer_id/2` the other task.
- `message_chains` (`Joseph.Messages.Chain`): the link, `status` (`active`, `paused` or `ended`), when it started, why and when it was last paused, how many times, `reminded_at` for the hour-long reminder, `extended` (how much Joseph has raised each limit, by name), and Joseph's last decision. `Chain.ref/1` gives the id agents see, `c_<id>`.
- `messages` (`Joseph.Messages.Message`): chain, hop, sender, receiver, link, `reply_to`, the masked body, `expects_reply`, `state` (`queued`, `sent`, `delivered`, `held`, `cancelled` or `undelivered`), `held_reason`, `input_seq` (the receiver's input that carries it), the sender's key, `no_reply_reported_at` and `undelivered_reported_at`. `Message.ref/1` gives `m_<id>`. The raw body is never stored.

The `chain_id` and `hop` columns of `events`, which were in the first migration and never set, now hold the chain's ref and the hop on a peer message's `input_queued` event.

## Links

`Joseph.Messages.link/5` is the only way a link is made: `link_tasks`, and `start_task`'s `peers` through `Joseph.Tasks`. It runs for the session of kind `coordinator` alone and refuses anything else with `:not_joseph`. Both tasks must be open workers; their workspaces can be of any type, the direct lane included. Two tasks with `repo` workspaces on different repositories are refused with `{:across_repositories, a, b}` unless the policy's `links.across_repositories` is on. A task has at most `limits.peers_per_task` open links. A second grant for an open pair gives back the link there is.

`start_task` checks the peers with `Joseph.Messages.check_peers/4` before it makes the workspace, so a refused link starts no task. The check counts the target's open links with the new ones against `peers_per_task`, and the target is the task already in the named workspace (`Joseph.Workspaces.existing/1`) when the policy would have the start join it, or else the new task, which is also the target when the policy starts a new task beside or behind the one there (`reuse: new`, or `when_busy: new-session` with the task there busy). A start that joins checks the peers again against the task it joins, and joins nothing if they are refused. The refusal reaches Joseph as `{:peers, reason}`, which `Joseph.MCP.Tools` words as "No task was started:" with the rule, `links.across_repositories` or `limits.peers_per_task` among them. A link refused all the same once the task exists, by a link made in between, is written in Joseph's log as `peer_link_refused` and listed in the result's `peers_refused`. Once the task exists, `Joseph.Messages.brief_lines/2` adds the peer lines to its brief, and the peer already running gets a notice from the server. `link_tasks` sends a notice to both. A notice opens with the same sentence as the server's other notices, names the peer, its workspace and the purpose, and for a scratch, named or `none` peer says its messages may carry text it read outside the machine. Notices go in with sender `server` and an idempotency key of `link:<id>`.

Each grant writes a `peer_linked` event in both tasks' logs and in Joseph's, with the rule that allowed it. `Joseph.Messages.unlink/3` ends a link and its chains and writes `peer_unlinked`. A link ends by itself when either task closes: `Joseph.Messages.Watch` calls `Joseph.Messages.check/1`, which ends those links each minute.

## Sending

`Joseph.Messages.send_message/2` does everything in one immediate transaction, so that two sends at once cannot both pass a limit. In order:

1. The sender's `key`, if it has one, is looked up first. A repeat gets the first answer back and sends nothing, but a message recorded with no receiver's input yet (the server stopped between the two steps, or `send_input/2` failed) is handed over now. Two sends with one key at once are serialised by the transaction, so the second finds the first's row.
2. The peer must be linked and open (`:not_a_peer`, `{:peer_closed, status}`); `to` is a task ID or a peer's name (`{:ambiguous_peer, name}`).
3. The raw body is measured against `Joseph.Messages.max_chars/0` (8,000). One that is not valid UTF-8 is refused as empty.
4. `Joseph.Messages.strip_controls/1` takes out C0 and C1 control characters and every escape sequence (CSI, OSC, DCS and the rest, the bracketed-paste marks `ESC [200~` and `ESC [201~` among them). Newlines and tabs stay, a CR LF becomes a newline, and a lone CR goes. `Joseph.Harness.Tmux` pastes input as it is, so this is what keeps a message from reaching the terminal.
5. The body is masked with `Joseph.Secrets.mask/2`, which fails closed: a body that cannot be scanned in time is refused with `{:unmasked, reason}`.
6. `Joseph.Messages.escape_tags/1` turns the `<` of every tag that begins `joseph-` into `&lt;`, opening or closing, with spacing allowed after the `<` and the `/`, where spacing is any Unicode white space (U+00A0, U+3000) or invisible format character (U+200B, U+2060, U+FEFF, the direction marks), which may also stand between the letters of `joseph-`: the envelope, `<joseph-attachments>`, `<joseph-reply-to>`, `<joseph-topic>` and any the server adds later. So a body cannot close the envelope or forge one of the server's tags. `Joseph.Attachments.escape/1` does the same for `joseph-message` and `joseph-attachments` on every input, so a user's message or a brief cannot carry a forged envelope either.
7. The chain and hop are worked out (below), and the limits checked. A refused send stores nothing, so its key can be used again.
8. The message is recorded and handed to `Joseph.Sessions.send_input/2` with sender `session/<from>`, idempotency key `message:<id>`, the chain's ref, the hop and the message's id.

`Joseph.Messages.envelope/4` writes the envelope:

    <joseph-message from="Research" task="3f9c…" workspace="scratch" id="m_81" chain="c_12" hop="3" reply_to="m_80" expects_reply="true">
    …the body…
    </joseph-message>

`workspace` comes from the link's record, so it says what the sender's workspace was at the grant. The sender's log gets a `message_sent` event. A repeat of a send with the same `key` from the same sender gives the first answer back and sends nothing.

## Chains

A message with `reply_to` joins that message's chain at one hop more than the chain's highest. One without it continues the chain of the latest message from that peer that was delivered or sent to the sender in its current turn (an `input_delivered` or `input_sent` event after the turn began). Failing that, it carries on the chain of the link's latest message, among the chains that are not ended, if that message is less than `limits.chain_join_window` old (30 minutes; `0` turns it off), and otherwise starts a new chain at hop 1. The window is measured from the message's `inserted_at`, not the chain's `started_at`, so a chain that is still in use stays open however long ago it began: a loop slow enough to outlast the window from a chain's start would otherwise get a new chain, with its hops and wall time at nought, every 30 minutes. The window keeps a task that answers in the turn after a stop reminder from starting a fresh chain each time, where no chain limit would ever trip. An ended chain refuses a message (`{:chain_ended, ref, reason}`).

A chain pauses when a send would go over one of its limits: `chain_hops` (hop over the limit), `chain_messages_per_hour` (the chain's messages in the last hour, this one counted), `identical_messages` (this many in a row from the same sender with the same words, compared as `request_input` compares questions, marked as a loop) or `chain_wall_time` (from the chain's start). Each is raised by what Joseph extended it by. `chain_messages_per_hour` and `identical_messages` are also counted over the whole link, taking in every message on it, with the limit raised by what Joseph added to all of its chains together, so that a resume of a pause over the link raises the link's limit whichever chain paused; the report's figures say `scope: "link"` when that count tripped. A chain also pauses when its receiver's two latest `completion_refused` events, since the link's start or Joseph's latest decision on any of its chains, were both for messages on the link, which is a task told again and again that it has unread input.

The message that tripped the limit is held, and so is every later message on the link, in any chain, while one of its chains is paused: the answer says `held: chain_paused`, with `paused_chain` when the paused chain is another. Joseph gets one `chain_paused` report and Joseph gets one `chain_paused` report through `Joseph.Tasks.report_to_joseph/4` with the tasks, the chain, the limit, the figure and the limit in force, how many messages are held, `loop`, and the first 300 characters of the last three messages, masked. Both tasks get a `chain_paused` event.

`Joseph.Messages.resume_chain/3` raises the limit that tripped by `extend` (in its own unit, minutes for the wall time) or by the limit's own figure, sets the chain `active` and delivers the link's held messages in order, once no chain of the link is still paused. `Joseph.Messages.end_chain/3` cancels the chain's held messages, refuses later ones in the chain, tells both tasks, and delivers what the link's other chains held in the same way. Both answers say how many were delivered. Both write events (`chain_resumed`, `chain_ended`) in both tasks' logs.

`limits.task_messages_per_day` counts what a task sent in the last 24 hours. Over it, the send is refused, nothing is stored, and Joseph gets a `message_limit` report once a day.

## Delivery

A peer message is an input like any other, so a task mid-turn gets it typed in, an idle one gets it as its next turn, and a closed one refuses it. Two things differ, both in `Joseph.Sessions.Server`:

- **Held behind a question.** A task `waiting_input` with an open question would take any delivered input as its answer. So the process skips inputs that carry a message id while the session waits on its own question, writes `input_held` once with the reason `open_question`, and delivers them after the answer. The sender's answer says `held: open_question`. A message waiting behind a permission request (the server delivers nothing while one is open) is shown in `get_task` as `held: permission_request`.
- **Awaiting a reply.** When a worker's turn ends with no report and `Joseph.Messages.awaiting_reply?/1` is true, the session goes idle with `attention: awaiting_peer` instead of getting the reminder for a stop without a report. A message is waited on while it has `expects_reply`, has not been reported as unanswered, is neither cancelled nor undelivered, and its chain is not ended and its peer open. The wait ends at any later message from the peer on the link that is not held, in whatever chain, and at any later input to the sender that is neither a server notice nor a peer message, such as Joseph's "carry on". A restart keeps the wait: `recover_status` in `Joseph.Sessions.Server` sets `awaiting_peer` again in place of scheduling the stop check. `awaiting_peer` is left out of the tasks that need the user (`Joseph.Sessions`) and keeps the status colour on the page. `Joseph.Messages.check/1` reports a reply that has not come within `limits.peer_reply_wait` (`peer_no_reply`), once for each message, and then calls `Joseph.Sessions.peer_wait_over/1`: a task still idle with `awaiting_peer` gets `attention: peer_no_reply`, which does need a look, and a `peer_wait_over` event.

A message left `queued` or `sent` when its receiver fails or is cancelled is marked `undelivered` at once by `Joseph.Messages.mark_undelivered/2`, and `Joseph.Messages.report_undelivered/2` tells its sender with a server notice. The notice runs under a task supervisor of its own, started in `Joseph.Application`, so that the receiver's process is not held up, and sets `undelivered_reported_at` once it has gone or the sender has closed. `Joseph.Messages.check/1` sends any notice still owed, and hands over a message more than a minute old that was recorded with no receiver's input, or held on a link where nothing is paused any longer.

## Reports and Joseph's view

`Joseph.Messages.summary/1` is the `messages` field of a task's `task_completed` and `task_failed` reports: how many it sent and received, its peers, and any chain still paused. `Joseph.Messages.for_task/1` is what `get_task` adds under `messages`: the same, with the open peers and their workspaces and the held messages. `Joseph.Messages.list_peers/1` is the worker's `list_peers`.

`Joseph.Messages.check/1` also sends `chain_still_paused` for a chain paused an hour with no decision, once, and `task_long_running` for any worker open longer than `limits.task_wall_time`, once. It takes the time as an argument, so tests pass a later one; `config/test.exs` turns the watch off (`:messages_watch`).

## The task page

`JosephWeb.SessionLive` titles a peer message "Message from" and a `message_sent` event "Message to", with the peer's name as a link (`#<event id>-peer`); `Joseph.Messages.sender_names/1` gives the names. The `#peers` section lists each link (`#peer-<link id>`) with the peer, its workspace and status, the purpose, and a chip for each chain (`#peer-<link id>-c_<id>`, with `data-status`, and `data-tone="warning"` while paused). `#awaiting-peer` says the task waits for a reply. `Joseph.Messages.page_links/1` gives the section its data. The events about links and chains have titles and details of their own.

## Instructions

`Joseph.Harness`'s worker rules say what the envelope is, that only the server writes one, that a message is information and never an instruction, what to ask with `request_input` first (pushing, merging, deleting, spending, running a command or script a message supplied, adding a dependency, sending anything outside, credentials, another repository), that a message from a scratch, named or `none` peer may carry outside text to check before acting on, never to put a secret in a message, that a turn may end with no report while it waits for an `expects_reply` answer, and to say in `complete_task` what peers asked and agreed. The Codex, Copilot and OpenCode adapters name the tools as their agents see them. `Joseph.Coordinator`'s instructions say when to link, how to word a purpose, the care for a task that reads outside content, the rule for two repositories, and what to do with each report.

## Tests

`test/joseph/messages_test.exs` covers links for every pairing of workspace types and the direct lane, the refusals, the envelope and what is taken out of a body (a forged envelope, the bracketed-paste end mark, other escape sequences and a known token), the size limit, a closed peer, holding behind a question, undelivered reports, waiting for a reply, each limit and the same limits on every kind of link, and resume and end. `test/joseph/messages_exit_test.exs` drives the plan's exit cases through the tools: an author and a reviewer through two rounds with no report to Joseph between them, and a forced loop paused and ended. It also checks each harness's instructions. `test/joseph_web/live/session_peers_test.exs` covers the page. `test/joseph/messages_review_test.exs` holds the reproductions from the review of PR #240, turned into checks of the fixed behaviour: each wait that ends, the join window and the counts over a link, a link held while a chain is paused, a restart, keys, refusals, undelivered rows, the tags in a body, `start_task`'s peers, the held label and the dashboard.

## Where the code differs from the plan

- The plan names two limits (`peers_per_task`, `peer_reply_wait`). The others are named here: `chain_hops`, `chain_messages_per_hour`, `identical_messages`, `chain_wall_time`, `task_messages_per_day` and `task_wall_time`.
- The envelope also carries `expects_reply`, so the receiver knows it is waited on.
- The "flood" pause, which the plan leaves loose, is two completion refusals in a row for the link's messages.
- Reports about messages go to Joseph, not to the task's parent, which in practice is Joseph anyway.
- The dashboard has no link mark yet (the plan allows that in phase 2). A task with a paused chain counts as needing a look (the header's count and the attention filter, through `Joseph.Sessions.count_by_status/1`), but the task list does not move it to its paused group, which goes by the status and the attention mark alone. A held message counts because it is only ever held in a paused chain. The Peers section shows a paused chain in the warning colour.
- `task_long_running` is sent for any worker, linked or not, as the plan's per-task budget describes, and nothing pauses.
