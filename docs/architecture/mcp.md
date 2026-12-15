# The MCP server

The JSON-RPC server on a Unix socket, the stdio bridge and the `joseph` command.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## The MCP server and the bridge: `Joseph.MCP`

`Joseph.MCP`: the JSON-RPC server on a Unix socket, tools by role, and the stdio bridge.
Tools only, no resources.
The bridge (`Joseph.MCP.Bridge`) sets its standard input and output to `latin1` so that bytes pass through unchanged; without that a character outside Latin-1 in a tool call ended the bridge and cut the agent off from the server for the rest of its session.
The bridge outlives the server, because Claude Code does not start an exited stdio MCP server again in an interactive session: when the socket goes it reconnects with a backoff of two seconds at most, as the same session (the token and the socket path do not change).
A call made while there is no connection waits up to `:wait` (a minute; thirty seconds for `joseph signal` and `joseph permission`) and then gets an error that says it was not made; a call cut off unanswered gets one that says its outcome is unknown, and only `initialize`, `tools/list` and `ping` are sent again.
After a reconnection the bridge sends `notifications/tools/list_changed` and the session's log gets a `bridge_reconnected` event.
`Joseph.MCP.Connection` traps exits so that an ordinary stop answers the call in hand first.
`test/joseph/mcp/bridge_test.exs` runs a bridge as a process of its own across a stop and start of the listener.
`Joseph.CLI` is the `joseph mcp | signal | permission | login` command (`bin/joseph` in development, the packaged `joseph` in a release).
