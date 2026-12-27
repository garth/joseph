# The terminal

tmux in control mode, shared by every browser attached to a session.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## The terminal: `Joseph.Terminal`

`Joseph.Terminal`: one tmux control-mode client per session, shared by every browser attached to it, with a take-control lock.
It tells its clients how many are attached (`clients` in the channel's join reply and a `clients` message when that changes), and lets the lock go when they come down to one.
What a client types goes to tmux as `send-keys` commands, which tmux would log for any agent to read. So the client's first command turns tmux's message log off, before anything can be typed, and a refusal is logged as a warning.
The session page shows the lock's button only while another window is attached.
The message box under the terminal sends through `Joseph.Sessions.send_input/2`, so its messages are logged and queued, which typing in the terminal is not; its helper line (`#input-help`) says so.
`JosephWeb.TerminalChannel` carries it to ghostty-web (vendored in `assets/vendor/ghostty-web`, driven from `assets/js/terminal.js`). ghostty-web 0.4.0 does not report the mouse or pass keys outside ASCII, so the hook does both. It also takes the focus as it opens, which would scroll a phone past a permission request above it, so `assets/js/open_in_place.js` opens it without moving the page.
An on-screen keyboard names no key for a letter, a digit or a space (its `keydown` has the code 229), so ghostty-web passes over them and the hook sends the text of the `beforeinput` event (`inputData` in `assets/js/terminal_keys.js`). A key ghostty-web did handle has its event stopped, so nothing is sent twice.
The keys under the terminal on a touch screen are `#terminal-keys`, drawn by `JosephWeb.TerminalComponents` and run by `touchKeys` in `assets/js/terminal_keys.js`; each is `#terminal-key-<name>`. The row is in every page, and `assets/css/app.css` shows it under `(pointer: coarse)` alone.
`keyData` gives what a key sends, and asks the renderer whether the program has set application cursor keys (`term.getMode(1)`), which changes the arrows.
Everything typed, on these keys or on a keyboard, goes through `push` in the hook, which sends only while the window is joined and may drive; the server checks the lock again.
The keys are greyed with `aria-disabled` and never `disabled`, because a press on a disabled button would take the focus from the terminal and close the keyboard.
Android gives a button the focus on a long press too, with no `mousedown` to stop, so the row prevents the default of each `touchstart` and works out taps, holds and swipes from the touches. A mouse and a screen reader still press with a click.
Android also opens the keyboard again at any touch while a field has the focus, so a key pressed after the keyboard was put away sets `inputmode="none"` on the terminal's field (`quiet`), and a touch on the terminal takes it off (`loud`).
ghostty-web cancels each touch on its canvas, and a web view that has just opened on a task's page gets its focus only from a tap that is not cancelled. So the hook keeps `touchend` from ghostty-web while `document.hasFocus()` is false, or the keyboard would not open, and moves the focus from the terminal's box to its field on the click that follows.
The row is sticky, so the terminal's box has `overflow-clip` and not `overflow-hidden`, which would make the box the thing it sticks to. `assets/js/viewport.js` writes `--keyboard-bottom` on it, which puts it above a keyboard that is drawn over the page.
The browser scrolls to the focused field when the keyboard opens, and ghostty-web puts its hidden field at the top of the terminal, so on a touch screen `app.css` moves the field to the bottom, where the prompt is.
`assets/test/terminal_keys.test.mjs` tests what is sent and `assets/test/terminal_keys_dom.test.mjs` the row in Chromium. The keyboard itself was tried on an Android emulator with Gboard, in Chrome and in the app; it has to be tried by hand, and has not been on a real phone.
A terminal is a shell, so the channel holds it to a device that is logged in.
`JosephWeb.TerminalChannel.token/2` signs the session and the device the page was rendered for, and the join is refused unless `Joseph.Auth.active_device?/1` says that device is still logged in.
The channel subscribes to `Joseph.Auth.live_socket_id/1` before it makes that check, and closes on the `disconnect` that `Joseph.Auth.revoke_device/2` broadcasts there; it looks the device up again every 30 seconds (`config :joseph, JosephWeb.TerminalChannel, recheck:`) in case the broadcast never came.
Closing it ends nothing in the pane: the agent and whatever was started there keep running.
It also takes the wheel from ghostty-web: `assets/js/wheel.js` (`wheelLines`, tested in `assets/test/wheel_test.mjs`) adds up the movement in pixels and gives one line for each line's height, at most a page at once and five pages a second, which go to the program as wheel reports, as arrow keys on the alternate screen, or to the page's scrollback.
The adapter starts Claude Code with `wheelScrollAccelerationEnabled: false` in its settings, so one report scrolls one line; an agent started before that keeps the old acceleration until it is started again.
Claude Code's fullscreen renderer works through this path.
Copies made by a program in the pane (a tmux paste buffer, or OSC 52 with `set-clipboard on`) reach the control client as `%paste-buffer-changed`; the process reads the buffer and the page writes it to the browser's clipboard.
A paste goes to `Joseph.Terminal.paste/3`, which brackets it when the pane has asked.
Nothing lets a program read the browser's clipboard.
