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
It also takes the wheel from ghostty-web: `assets/js/wheel.js` (`wheelLines`, tested in `assets/test/wheel_test.mjs`) adds up the movement in pixels and gives one line for each line's height, at most a page at once and five pages a second, which go to the program as wheel reports, as arrow keys on the alternate screen, or to the page's scrollback.
The adapter starts Claude Code with `wheelScrollAccelerationEnabled: false` in its settings, so one report scrolls one line; an agent started before that keeps the old acceleration until it is started again.
Claude Code's fullscreen renderer works through this path.
Copies made by a program in the pane (a tmux paste buffer, or OSC 52 with `set-clipboard on`) reach the control client as `%paste-buffer-changed`; the process reads the buffer and the page writes it to the browser's clipboard.
A paste goes to `Joseph.Terminal.paste/3`, which brackets it when the pane has asked.
Nothing lets a program read the browser's clipboard.
