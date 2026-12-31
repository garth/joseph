# Joseph's session and the policy

The agent the user talks to: its session, the delegation policy the server enforces, and the harness, model and effort of every session.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## The policy: `Joseph.Policy`

`Joseph.Policy`: reads Joseph's `AGENTS.md` from the config location (`JOSEPH_CONFIG_DIR`), falling back to `priv/templates/AGENTS.md`.
It enforces `delegation.default_harness`, `default_model`, `default_effort`, `reuse`, `when_busy` and `max_concurrent`, the `coordinator` section (`harness`, `model`, `effort`), and `workspaces.default`, `scratch_ttl`, `repo_finish` and `git_mode`.
`per-topic` is enforced as `per-workspace`.
`connectors` is a list of `%{server, label, read, sources}`, and `connector/2` says of a tool's name and the server Claude Code gives for it whether the tool reads (`{:read, connector}`), changes (`{:change, connector}`, which is every tool of a listed server that is not on its `read` list), goes by the connector's name with no certainty that it is the connector's (`{:unsure, connector}`) or belongs to no connector (`nil`, also when the policy cannot be read); the permission request uses it ([harnesses.md](harnesses.md)).
Two entries that a tool's name or a person could take for each other (the same server, one that begins with the other and `__`, or the same label) are an error of the policy.
`Joseph.Preferences.connectors/0` gives the list for the launch of a task's agent and keeps, under `policy.connectors`, whether the last policy that could be read had any: a policy that cannot be read is an error there only when it did.
A file that is missing or has no `connectors` key is an error there too after a policy that had some, and only `connectors: []` takes them away, so a file that was lost or cut short does not launch agents without the gate.
Any other key is accepted and ignored.
`Joseph.Tasks.Dispatcher` starts tasks that had to wait.
Every decision is a `policy_decision` event.

## Joseph's session: `Joseph.Coordinator`

### The agent, and what counts as an answer

`Joseph.Coordinator`: Joseph's session.
Its agent is launched with `--tools "" --strict-mcp-config` in Claude Code (read-only, with Codex's own tools off, in Codex, with `--available-tools joseph` in Copilot, and with permission rules that refuse every tool but the joseph ones, each named, in OpenCode), so it has the server's MCP tools and nothing else, and it talks to the user through `notify_user`.
It is told so in its instructions and in an opening message from the server (`Joseph.Coordinator.opening/0`).
When a turn still ends with nothing said to the user and no reaction to their message, the session server passes on the harness's `last_assistant_message` as a `user_notified` event with `source: "reply"`, only from the conversation in use.
What counts as nothing said is `said_enough?/1`: since the input that began the turn (the latest `input_delivered` written when the agent took an input up, or an `input_sent` from the user typed in during the turn; `turn_start?/3`), a `user_notified`, or in a turn that began with a message from the user a `reacted_to_user`, exists.
`find_turn_start/2` reads the input events newest first, fifty at a time, until one begins a turn, so any number of reports typed in mid-turn cannot push the start out of reach (looking at the latest fifty alone once made a long turn count as answered and dropped its closing text); only when no input has ever begun a turn, the turn that answered the opening message, does it count as said enough.
A report, nudge or reminder typed in mid-turn does not begin a turn: it once did, which put a `notify_user` from earlier in the turn before the start and made the closing text repeat it.

### One open conversation

`Joseph.Coordinator.restart/1` starts a new conversation.
The reports the old one had not read go to it ([sessions.md](sessions.md#reports-a-conversation-had-not-read-josephtaskshandover)); the user's unread messages do not.
There is one open session of kind `coordinator` at most: `Joseph.Sessions.create_session/1` refuses another in its immediate transaction (`{:error, {:coordinator_in_use, session}}`), and `ensure_started/0` then uses that one.
The one in use (`Joseph.Sessions.coordinator/0`) is the newest conversation by number while it is open, never an older one, so a conversation left open beside a newer one can never pass for the one in use.
An older release could leave two open, so `ensure_started/0` cancels every open one but the newest, three tries each (`end_retry_ms` under `config :joseph, Joseph.Coordinator`), logs one it cannot end, and creates no conversation while one is open (`{:error, {:conversations_open, ids}}`); `restart/1` cancels them all, oldest first, so the one in use goes last, and returns the error and starts nothing when one cannot be cancelled.
A conversation that has ended takes nothing from its agent, whose old token still works: its signals record no ID, settings or notification, and a turn's end only stops the agent; and no closed session takes a `user_notified` or `reacted_to_user` (`{:error, :conversation_ended}`), so a `notify_user` let in just before a reset reaches nobody.
A closed session of kind `coordinator` takes no event at all but the clean-up after an archive (`files_removed`, `files_kept`, `workspace_removed`, `workspace_kept`), and a memory change runs in its session's own process through `Joseph.Sessions.while_open/2`, so a reset cannot come between the change and its record.
It starts with the web server (`JOSEPH_COORDINATOR=0` turns that off).

## Harness, model and effort

Harness, model and effort: a session row holds `model` and `effort` (what it was launched with; `nil` leaves it to the harness) and `model_in_use` and `effort_in_use` (what the harness last reported, written with a `settings_in_use` event).
An adapter's optional `options/0` lists the models and effort levels it takes, and `Joseph.Harness.check/3` refuses anything else before a session is created.
`start_task` takes `harness`, `model` and `effort`; the policy's `delegation.default_model` and `default_effort` fill in what it leaves out, and `coordinator.harness`, `model` and `effort` set Joseph's own.
A request that would join a session and names settings that session does not have gets the decision `ask`.
`Joseph.Preferences` holds the harness, model and effort the user chose in the settings overlay, for Joseph and for tasks, in the `preferences` table: the harness under `coordinator.harness` and `delegation.default_harness`, and a model and effort for each harness under keys that end in its name (`delegation.default_model:codex`; the migration `20261213090000` renamed the older keys to `:claude-code`).
The model and effort in AGENTS.md belong to the harness AGENTS.md names.
`Joseph.Preferences.policy/0` is the policy with those put in before the ones in AGENTS.md, with `harness_defaults` holding the task choices of every harness, which `Joseph.Tasks` uses for a task in a harness that is not the default, and is what `Joseph.Tasks.delegate/2` and `Joseph.Coordinator` launch from, so the order is the request, the app, AGENTS.md, the harness.
A saved value the harness no longer takes is passed over.
Joseph's instructions list the options and defaults (`Joseph.Coordinator.instructions/1`), and standing rules go in the body of AGENTS.md. The rules for sparing a plan's allowance (session reuse, short messages, `get_usage` pacing, retries, review rounds) are built in, in `economy/0` of `Joseph.Coordinator`, so they reach every install; the starter template does not repeat them.
Claude Code writes the model and the effort on each reply in its transcript (`message.model`, and `perTurnEffort` or `effort` beside the message), and gives the effort in its `Stop` hook as well.
The session server asks `in_use/2` at each signal, every five seconds during a turn until both are known and every 30 seconds after that (`config :joseph, :in_use_interval`), and once more when the session closes, because a worker that does its task in one turn completes before `Stop` runs.
`Joseph.Sessions.backfill_in_use/0` runs at boot and fills in closed sessions whose transcripts are still there.
The session page and Joseph's header show `settings_label/1`; a task card shows `short_settings_label/1` (`claude-code · opus 5.5 · medium`, a full model name cut by `short_model/1`), with the full label in its `title`.
None of this is a documented interface, so check `Joseph.Harness.ClaudeCode.in_use/2` when Claude Code is updated.

## Projects: `Joseph.Projects`

Projects: `Joseph.Projects` names the project of a task (the repository of a `repo` workspace or the name of a `named` one, otherwise none).
Projects have no colours now: the web app colours by topic (below).
`notify_user` takes an optional `about` (task IDs, task names, project names), which the server stores as `projects` in the `user_notified` event, with the IDs of the tasks it names as `tasks`; without it both are inferred from the turn (`tags/2`, `inferred/1`).
It also takes `title`, which names a question in the Needs you list, and `replaces`, the seq of an earlier message whose question the new one replaces or withdraws ([conversation.md](conversation.md#what-needs-the-user-josephneeds)).
With a question it takes `later`, which puts it under Later until a date, a task's end or the user's word, or `default`, which makes it optional, and `needs_you` lists, settles and moves the questions of every conversation and the rows of pull requests.
`Joseph.Push.Notifier.notification/1` gives no notification for a `user_notified` that has `later`, so a message sent straight to Later reaches the phone only when its row comes back.
Events from before `tasks` was stored match no task.
Nothing shows `projects` any more, but it is still stored.
