# The MCP server

The JSON-RPC server on a Unix socket, the stdio bridge and the `joseph` command.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## The MCP server and the bridge: `Joseph.MCP`

`Joseph.MCP`: the JSON-RPC server on a Unix socket, tools by role, and the stdio bridge.
A tool can also depend on the caller itself (`available?/3` in `Joseph.MCP.Tools`): `push_branch` and `fetch_remote` are listed for a session that runs in the sandbox on a branch of its own and are unknown tools to any other ([sandbox.md](sandbox.md#the-push)).
The answer to `start_task` has a `sandbox_ignored` when AGENTS.md has a mistake in its `sandbox` section on a server with no sandbox ([sandbox.md](sandbox.md)).
On a server with a sandbox set up, `Joseph.MCP.Server` also starts a listener for the tasks' socket (`Joseph.MCP.TasksSocket`); [sandbox.md](sandbox.md#the-tasks-socket) has when it exists and who it serves.
A failure to open it is logged and does not stop the main socket.
A connection reads the session of its token with `Joseph.MCP.session/1`, which only reads, and decides whether its socket serves that session before it records a reconnect.
`Joseph.MCP.standing/1` then says whether the token still works.
The main socket takes any session.
Tools only, no resources.
The bridge (`Joseph.MCP.Bridge`) sets its standard input and output to `latin1` so that bytes pass through unchanged; without that a character outside Latin-1 in a tool call ended the bridge and cut the agent off from the server for the rest of its session.
The bridge outlives the server, because Claude Code does not start an exited stdio MCP server again in an interactive session: when the socket goes it reconnects with a backoff of two seconds at most, as the same session (the token and the socket path do not change).
A call made while there is no connection waits up to `:wait` (a minute; thirty seconds for `joseph signal` and `joseph permission`) and then gets an error that says it was not made; a call cut off unanswered gets one that says its outcome is unknown, and only `initialize`, `tools/list` and `ping` are sent again.
After a reconnection the bridge sends `notifications/tools/list_changed` and the session's log gets a `bridge_reconnected` event.
`Joseph.MCP.Connection` traps exits so that an ordinary stop answers the call in hand first.
`test/joseph/mcp/bridge_test.exs` runs a bridge as a process of its own across a stop and start of the listener.
`Joseph.CLI` is the `joseph mcp | signal | permission | login` command (`bin/joseph` in development, the packaged `joseph` in a release).

### Requests that fail, and what is logged of them

`Joseph.MCP.Protocol.handle_line/2` catches whatever a request raises, exits with or throws, so a call to a session that does not answer in time ends in an error and the connection lives on.
A tool call gets a result with `isError`, and any other request gets the error `-32603`. Both say that it is not known whether the request took effect.
The log gets the kind of failure and the place (`Joseph.Failure.describe/3`), without the request.
The check of the token comes before the work. When it cannot be made, because the database does not answer for example, a tool call is told that it was not made and can be repeated, and any other request gets the error `-32004` (`Protocol.not_checked/0`) with the same text. That holds for a token that could not be checked as the bridge connected too: it is checked again with each request.
A hook runs only once, so `joseph signal` and `joseph permission` make their request again after that error, every 250 ms for up to five seconds (`Joseph.Harness.Signal`).
The connection's state and messages hold the token and the text of requests, so `Joseph.MCP.Connection.format_status/1` keeps both out of what OTP prints about the process, and `Joseph.CrashLog` leaves them out of any crash report ([operations.md](operations.md#the-log-josephcrashlog)).
`test/joseph/mcp/connection_test.exs` crashes a connection with a token and with a request in hand and reads the captured log.

### Messages shown in a refusal

A `complete_task` that finds input the agent may not have read is refused with that input in the answer.
`Joseph.MCP.Protocol.serve/3` sends the answer and then calls `Joseph.Sessions.refusal_sent/3`, which marks the inputs as delivered. When the answer could not be sent, or the call timed out before there was one, they stay unread and the next `complete_task` gets them again.
"Sent" means written to the bridge's socket. The server cannot see whether the harness was still waiting for the bridge.
`Joseph.MCP.Protocol.handle_line/2` only returns the answer, so a test that needs the messages marked uses `serve/3`, or `shown/2` of `Joseph.SessionHelpers`.

### How long a token works

`Joseph.MCP.token/1` signs the session's id, with no date in it. `Joseph.MCP.authenticate/1` reads the session's row and refuses a token whose session is archived, or was completed, failed or cancelled more than ten minutes ago (`@grace`).
`Joseph.MCP.check/1` reads the row again on every request, so a bridge that stays connected loses its access at the same moment.
The ten minutes let an agent whose reply was lost repeat its `complete_task`, and let the harness's hook report the end of the turn. `Joseph.MCP.Tools.call/3` refuses the other tools as soon as the session has ended.
After that a request gets the error `-32001`, except those from the hooks of a harness left open: `joseph signal` is answered with nothing recorded, and `joseph permission` gets no decision, so that neither shows an error in the agent's terminal.
The signal of a turn's end does one thing more. A last turn can go on for longer than ten minutes after `complete_task`, and its end is what stops the agent, so `Joseph.MCP.authenticate/1` gives `{:error, {:ended, session_id}}` for a session that is closed and not archived, and `turn_ended` or `turn_failed` from it calls `Joseph.Sessions.last_turn_ended/1`, which stops that session's own agent and nothing else.
A connection with a refused token cannot ask for a login link. Only one that presents the empty token, as `joseph login` does, can.
