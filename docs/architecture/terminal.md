# The terminal

tmux in control mode, shared by every browser attached to a session.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## The terminal: `Joseph.Terminal`

`Joseph.Terminal`: one tmux control-mode client per session, shared by every browser attached to it, with a take-control lock.
It tells its clients how many are attached (`clients` in the channel's join reply and a `clients` message when that changes), and lets the lock go when they come down to one.
What a client types goes to tmux as `send-keys` commands, which tmux would log for any agent to read. So the client's first command turns tmux's message log off, before anything can be typed, and a refusal is logged as a warning.
The session page shows the lock's button only while another window is attached.
The message box under the terminal sends through `Joseph.Sessions.send_input/2`, so its messages are logged and queued, which typing in the terminal is not; its helper line (`#input-help`) says so.
`JosephWeb.TerminalChannel` carries it to ghostty-web (vendored in `assets/vendor/ghostty-web`, driven from `assets/js/terminal.js`). ghostty-web 0.4.0 does not report the mouse or pass keys outside ASCII, so the hook does both.
A terminal is a shell, so the channel holds it to a device that is logged in.
`JosephWeb.TerminalChannel.token/2` signs the session and the device the page was rendered for, and the join is refused unless `Joseph.Auth.active_device?/1` says that device is still logged in.
The channel subscribes to `Joseph.Auth.live_socket_id/1` before it makes that check, and closes on the `disconnect` that `Joseph.Auth.revoke_device/2` broadcasts there; it looks the device up again every 30 seconds (`config :joseph, JosephWeb.TerminalChannel, recheck:`) in case the broadcast never came.
Closing it ends nothing in the pane: the agent and whatever was started there keep running.
It also takes the wheel from ghostty-web: `assets/js/wheel.js` (`wheelLines`, tested in `assets/test/wheel_test.mjs`) adds up the movement in pixels and gives one line for each line's height, at most a page at once and five pages a second, which go to the program as wheel reports, as arrow keys on the alternate screen, or to the page's scrollback.
The adapter starts Claude Code with `wheelScrollAccelerationEnabled: false` in its settings, so one report scrolls one line; an agent started before that keeps the old acceleration until it is started again.
Claude Code's fullscreen renderer works through this path.
A new tmux paste buffer reaches the control client as `%paste-buffer-changed`, whichever program made it and in whichever session.
The process passes it on only within two seconds of a selection with the mouse in its own terminal, to the client that made the selection, and once for each. It tells a selection from the mouse reports the page sends as input (`watch_mouse/3`): the left button let go somewhere else than it went down, or twice in one place within half a second.
tmux does not say which session made a buffer, so `copied/2` also checks that each line of it, white space aside, is in what the pane shows (`Joseph.Harness.Tmux.screen/1`, `capture-pane -p -J`). A buffer that fails the check is left alone and does not use up the selection, so the copy the selection makes still comes through. A program in another session can still copy text that is on this pane's screen in that moment.
`set-clipboard external` (`Joseph.Harness.Tmux.no_program_clipboard/0`, set at each start of a session and when a terminal opens) stops tmux making buffers from OSC 52. The sequence still reaches ghostty-web in the output, which ignores it; `assets/test/terminal_clipboard_dom.test.mjs` checks that in a browser, so run it after updating ghostty-web.
A paste goes to `Joseph.Terminal.paste/3`, which brackets it when the pane has asked.
Nothing lets a program read the browser's clipboard.
