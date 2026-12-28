// The terminal of a session: ghostty-web in the page, fed by the
// "terminal:<session id>" channel. The code keeps to the part of the API
// that xterm.js also has, so another renderer can take its place.

import {userSocket} from "./user_socket.js"
import {init, Terminal, FitAddon} from "../vendor/ghostty-web/ghostty-web.js"
import {openInPlace} from "./open_in_place.js"
import {followField, keyData, loud, quiet, touchKeys} from "./terminal_keys.js"
import {wheelLines} from "./wheel.js"

let ready = null

function bytes(base64) {
  const text = atob(base64)
  const out = new Uint8Array(text.length)
  for (let i = 0; i < text.length; i++) out[i] = text.charCodeAt(i)
  return out
}

function newClientId() {
  if (window.crypto && crypto.randomUUID) return crypto.randomUUID()
  return `${Date.now()}-${Math.random().toString(16).slice(2)}`
}

// What a terminal says back when a program asks it something: device
// attributes, the cursor position, a mode or a colour. tmux has already
// answered the program, so a second answer from the browser would reach
// it as if it had been typed.
const REPLY = new RegExp(
  "^(?:" +
    [
      "\\x1b\\[[?>]?[\\d;]*c",
      "\\x1b\\[\\d+;\\d+R",
      "\\x1b\\[\\??\\d*n",
      "\\x1b\\[\\?[\\d;]*\\$y",
      "\\x1b\\[\\?[\\d;]*u",
      "\\x1bP[^\\x1b]*\\x1b\\\\",
      "\\x1b\\][^\\x07\\x1b]*(?:\\x07|\\x1b\\\\)",
    ].join("|") +
    ")+$"
)

// F3 with a modifier has the shape of a cursor position report.
const MODIFIED_F3 = /^\x1b\[1;[2-8]R$/

function isReply(data) {
  return REPLY.test(data) && !MODIFIED_F3.test(data)
}

function copiedMessage(text) {
  const count = [...text].length
  return count === 1 ? "Copied 1 character" : `Copied ${count} characters`
}

export const TerminalHook = {
  async mounted() {
    this.client = newClientId()
    this.controller = null
    this.clients = 1
    this.screen = this.el.querySelector("[data-terminal-screen]")
    this.stateEl = this.el.querySelector("[data-terminal-state]")
    this.sizeEl = this.el.querySelector("[data-terminal-size]")
    this.button = this.el.querySelector("[data-terminal-control]")
    this.copyButton = this.el.querySelector("[data-terminal-copy]")
    this.pasteButton = this.el.querySelector("[data-terminal-paste]")
    this.copyIcon = this.copyButton.querySelector("[class*=hero-]")
    this.copyDot = this.copyButton.querySelector("[data-terminal-copy-ready]")
    this.state = ""
    this.pending = null

    ready = ready || init()
    await ready
    if (this.gone) return

    this.term = new Terminal({
      fontSize: 13,
      fontFamily: "ui-monospace, 'JetBrains Mono', 'Cascadia Code', Menlo, Consolas, monospace",
      cursorBlink: true,
      scrollback: 5000,
      // Catppuccin Mocha, in light mode too: a terminal is a dark thing.
      theme: {
        background: "#181825",
        foreground: "#cdd6f4",
        cursor: "#f5e0dc",
        cursorAccent: "#181825",
        selectionBackground: "#585b70",
        black: "#45475a",
        red: "#f38ba8",
        green: "#a6e3a1",
        yellow: "#f9e2af",
        blue: "#89b4fa",
        magenta: "#f5c2e7",
        cyan: "#94e2d5",
        white: "#bac2de",
        brightBlack: "#585b70",
        brightRed: "#f38ba8",
        brightGreen: "#a6e3a1",
        brightYellow: "#f9e2af",
        brightBlue: "#89b4fa",
        brightMagenta: "#f5c2e7",
        brightCyan: "#94e2d5",
        brightWhite: "#a6adc8",
      },
    })
    this.fit = new FitAddon()
    this.term.loadAddon(this.fit)
    openInPlace(this.term, this.screen)

    this.term.onData(data => {
      if (isReply(data)) return
      this.settle()
      this.type(data)
    })

    // ghostty-web drops a key that produces a character outside ASCII, such
    // as é on a keyboard that has it, so those are sent from here.
    this.term.attachCustomKeyEventHandler(event => {
      if (event.type !== "keydown" || event.ctrlKey || event.metaKey || event.isComposing) return false
      const characters = [...event.key]
      if (characters.length !== 1 || characters[0].codePointAt(0) < 0x80) return false
      this.settle()
      this.type(event.key)
      event.preventDefault()
      return true
    })

    this.settle = followField(this.term.textarea, {
      send: text => this.type(text),
      ctrl: () => this.keys.ctrl(),
    })
    // ghostty-web gives its box the focus as it opens and when it is asked
    // to take it. What is typed belongs in the field.
    const toField = () => this.term.textarea.focus({preventScroll: true})
    this.screen.addEventListener("focus", toField)
    if (document.activeElement === this.screen) toField()

    this.keys = touchKeys(this.el.querySelector("[data-terminal-keys]"), {
      send: name => this.push(keyData(name, {application: this.term.getMode(1)})),
      refused: () => this.say(this.attached() ? "Another window has control" : "Not attached"),
      touched: () => {
        this.settle()
        quiet(this.screen)
      },
      scroll: by => window.scrollBy({top: by, behavior: "instant"}),
    })
    this.screen.addEventListener("touchstart", () => loud(this.screen), {capture: true, passive: true})
    // ghostty-web cancels each touch on its canvas. The Android app's page
    // has no focus when it opens straight on a task, as from a
    // notification, and gets it from a tap that is not cancelled. Until
    // then the keyboard would not open. The browser gives such a tap to
    // the terminal's box, so its click moves the focus on to the field.
    this.screen.addEventListener("touchend", event => {
      if (document.hasFocus()) return
      event.stopPropagation()
      this.screen.addEventListener("click", () => this.term.textarea.focus({preventScroll: true}), {once: true})
    }, true)
    // The box can have the focus too, after Take control for one, and a
    // phone would begin what is typed there with a capital.
    this.screen.setAttribute("autocapitalize", "off")

    this.button.addEventListener("click", () => {
      const mine = this.controller === this.client
      if (this.attached()) this.channel.push(mine ? "release_control" : "take_control", {})
      this.term.focus()
    })

    // Every paste goes through the server, which knows whether the program
    // has asked for bracketed paste. This is ahead of ghostty-web's own
    // paste handlers, which would type the text as well.
    this.screen.addEventListener("paste", event => {
      event.preventDefault()
      event.stopPropagation()
      const text = event.clipboardData && event.clipboardData.getData("text/plain")
      if (text) this.paste(text)
    }, true)

    this.copyButton.addEventListener("click", () => this.copyNow())
    this.pasteButton.addEventListener("click", () => this.pasteClipboard())

    this.reportMouse()

    this.observer = new ResizeObserver(() => {
      clearTimeout(this.resizeTimer)
      this.resizeTimer = setTimeout(() => this.claimSize(), 150)
    })
    this.observer.observe(this.screen)

    this.join()

    // A link that ends in this terminal's id is from a row that asks for an
    // answer to a prompt in it, so the reader can type at once.
    if (location.hash === `#${this.el.id}`) {
      this.el.scrollIntoView({block: "center"})
      this.term.focus()
    }
  },

  join() {
    // Read afresh at each join: a page that comes back after the server
    // restarted has been given a new token by then.
    this.channel = userSocket().channel(this.el.dataset.topic, () => ({
      token: this.el.dataset.token,
      client: this.client,
    }))

    this.channel.on("output", ({data}) => this.term.write(bytes(data)))
    this.channel.on("resized", ({cols, rows}) => this.setSize(cols, rows))
    this.channel.on("control", ({controller}) => this.setController(controller))
    this.channel.on("clients", ({count}) => this.setClients(count))
    this.channel.on("closed", () => {
      this.joined = false
      this.keys.enable(false)
      this.setState("The session has ended")
    })
    this.channel.on("clipboard", ({text}) => this.offer(text))
    this.channel.on("clipboard_refused", () => this.say("That was too much to copy"))

    // While the connection is away the channel keeps what it is given and
    // sends it when it is back, to a screen that may have changed. So
    // nothing is given to it until it has joined again.
    this.channel.onError(() => {
      if (!this.joined) return
      this.joined = false
      this.keys.enable(false)
      this.settle()
      this.setState("Reconnecting")
    })

    // The same reply arrives again whenever the connection comes back, and
    // its snapshot begins by resetting the terminal.
    this.channel
      .join()
      .receive("ok", reply => {
        this.joined = true
        this.setSize(reply.cols, reply.rows)
        this.term.write(bytes(reply.snapshot))
        this.clients = reply.clients || 1
        this.setController(reply.controller)
        this.claimSize()
      })
      .receive("error", ({reason}) => {
        this.joined = false
        this.keys.enable(false)
        this.setState(reason === "not_running" ? "The agent is not running" : "Could not attach")
        if (reason !== "not_running") this.channel.leave()
      })
  },

  // ghostty-web does not tell the program about the mouse, so this does,
  // in the SGR form, whenever the program has asked for mouse reports.
  // Holding Shift leaves the mouse to the browser, for selecting text:
  // ghostty-web copies a selection made that way when the button comes up.
  reportMouse() {
    const tracking = event => this.attached() && this.mayDrive() && this.term.hasMouseTracking() && !event.shiftKey

    const send = (button, event, release = false, count = 1) => {
      const canvas = this.screen.querySelector("canvas") || this.screen
      const box = canvas.getBoundingClientRect()
      const clamp = (value, max) => Math.min(max, Math.max(1, value))
      const x = clamp(Math.floor((event.clientX - box.left) / (box.width / this.term.cols)) + 1, this.term.cols)
      const y = clamp(Math.floor((event.clientY - box.top) / (box.height / this.term.rows)) + 1, this.term.rows)
      const code = button + (event.altKey ? 8 : 0) + (event.ctrlKey ? 16 : 0)
      const report = `${code};${x};${y}`
      if (button >= 32 && button < 64 && report === this.lastMotion) return
      this.lastMotion = report
      this.channel.push("input", {data: `\x1b[<${report}${release ? "m" : "M"}`.repeat(count)})
    }

    // The wheel scrolls one line for each line's height of movement, and it
    // does so wherever the scrolling goes: to the program as wheel reports
    // when it has asked for the mouse, as arrow keys on the alternate
    // screen, and otherwise to the scrollback kept here. ghostty-web's own
    // handling is never reached. It sends arrow keys by the event with the
    // remainder lost, and nothing there can be set.
    const lines = wheelLines()

    this.term.attachCustomWheelEventHandler(event => {
      const canvas = this.screen.querySelector("canvas") || this.screen
      const lineHeight = canvas.getBoundingClientRect().height / this.term.rows
      const count = lines(event, {lineHeight, rows: this.term.rows})
      if (count === 0) return true

      if (tracking(event)) {
        send(count < 0 ? 64 : 65, event, false, Math.abs(count))
      } else if (this.term.buffer.active.type === "alternate") {
        const key = count < 0 ? "\x1b[A" : "\x1b[B"
        if (this.attached() && this.mayDrive()) this.channel.push("input", {data: key.repeat(Math.abs(count))})
      } else {
        this.term.scrollLines(count)
      }
      return true
    })

    this.pressed = null

    this.screen.addEventListener("mousedown", event => {
      if (!tracking(event) || event.button > 2) return
      this.pressed = event.button
      this.term.focus()
      send(event.button, event)
      event.stopPropagation()
      event.preventDefault()
    }, true)

    this.onMouseUp = event => {
      if (this.pressed === null) return
      const button = this.pressed
      this.pressed = null
      if (this.attached()) send(button, event, true)
    }
    window.addEventListener("mouseup", this.onMouseUp, true)

    this.screen.addEventListener("mousemove", event => {
      if (this.pressed === null || !tracking(event)) return
      if (!this.term.getMode(1002) && !this.term.getMode(1003)) return
      send(32 + this.pressed, event)
      event.stopPropagation()
    }, true)

    this.screen.addEventListener("contextmenu", event => {
      if (tracking(event)) event.preventDefault()
    })
  },

  // Text a program in the terminal has copied. A browser may refuse to
  // write to the clipboard when the user has not just pressed something,
  // as Safari does, or when the page is in the background. The text then
  // waits for the Copy button.
  async offer(text) {
    if (document.hasFocus() && await this.write(text)) {
      this.setPending(null)
      this.copied()
      this.say(copiedMessage(text))
    } else {
      this.setPending(text)
      this.say("Press Copy to put it on the clipboard")
    }
  },

  // The Copy button: what a program has copied and the browser would not
  // take, or else the selection, or else the whole screen as it shows.
  async copyNow() {
    const text = this.pending || this.term.getSelection() || this.screenText()
    if (!text) return this.say("Nothing to copy")
    if (await this.write(text)) {
      this.setPending(null)
      this.copied()
      this.say(copiedMessage(text))
    } else {
      this.say("The browser did not allow the copy")
    }
    this.term.focus()
  },

  async write(text) {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      try {
        await navigator.clipboard.writeText(text)
        return true
      } catch (_error) {
        // Fall through to the older way.
      }
    }
    const focused = document.activeElement
    const area = document.createElement("textarea")
    area.value = text
    area.setAttribute("readonly", "")
    area.style.cssText = "position:fixed;left:-9999px;top:0;opacity:0"
    document.body.appendChild(area)
    area.select()
    let done = false
    try {
      done = document.execCommand("copy")
    } catch (_error) {
      done = false
    }
    area.remove()
    if (focused && focused.focus) focused.focus()
    return done
  },

  // The lines on screen, with the space at the end of each taken off.
  screenText() {
    const buffer = this.term.buffer.active
    const scrolled = typeof this.term.getViewportY === "function" ? Math.round(this.term.getViewportY()) : 0
    const first = Math.max(0, buffer.length - this.term.rows - scrolled)
    const lines = []
    for (let y = first; y < first + this.term.rows; y++) {
      const line = buffer.getLine(y)
      let text = ""
      // An empty cell is a space, except the second half of a wide character.
      for (let x = 0; line && x < line.length; x++) {
        const cell = line.getCell(x)
        if (cell && cell.getWidth() !== 0) text += cell.getChars() || " "
      }
      lines.push(text.trimEnd())
    }
    while (lines.length && lines[lines.length - 1] === "") lines.pop()
    return lines.join("\n")
  },

  // The Copy button is an icon. While a copy waits for a press it has a dot
  // and a brighter fill, and its name says so.
  setPending(text) {
    this.pending = text
    const ready = text !== null
    this.copyButton.setAttribute("aria-label", ready ? "Copy ready" : "Copy")
    this.copyButton.title = ready
      ? "Copy what the program copied"
      : "Copy what the program copied, or the selection, or the screen"
    this.copyButton.classList.toggle("bg-white/20", ready)
    this.copyButton.classList.toggle("text-white", ready)
    if (this.copyDot) this.copyDot.hidden = !ready
    this.showCopyIcon(ready ? "hero-document-duplicate" : null)
  },

  // A tick on the Copy button for a moment after a copy.
  copied() {
    clearTimeout(this.copiedTimer)
    this.showCopyIcon("hero-check")
    this.copyButton.setAttribute("aria-label", "Copied")
    this.copiedTimer = setTimeout(() => this.setPending(this.pending), 1500)
  },

  showCopyIcon(name) {
    if (!this.copyIcon) return
    if (name !== "hero-check") clearTimeout(this.copiedTimer)
    const icon = name || "hero-document-duplicate"
    this.copyIcon.classList.remove("hero-document-duplicate", "hero-check")
    this.copyIcon.classList.add(icon)
  },

  // The Paste button. The clipboard is only ever read here and in the
  // browser's own paste, both of them the user's doing: nothing the
  // terminal or the server sends can ask for it.
  async pasteClipboard() {
    if (!navigator.clipboard || !navigator.clipboard.readText) {
      return this.say("This browser only pastes from the keyboard or its menu")
    }
    try {
      const text = await navigator.clipboard.readText()
      if (text) this.paste(text)
      else this.say("The clipboard has no text")
    } catch (_error) {
      this.say("The browser did not allow the paste")
    }
    this.term.focus()
  },

  paste(text) {
    if (!this.attached()) return this.say("Not attached")
    if (!this.mayDrive()) return this.say("Another window has control")
    this.channel.push("paste", {text}).receive("error", ({reason}) => {
      this.say(reason === "too_large" ? "That is too much to paste at once" : "Could not paste")
    })
  },

  // What was typed, on a keyboard of any kind. The answer is whether the
  // program was sent just that, and not a code made with Ctrl or nothing.
  type(data) {
    if (!this.attached() || !this.mayDrive()) return false
    const typed = this.keys.typed(data)
    this.push(typed)
    return typed === data
  },

  // Everything typed goes through here, the touch keys included. The server
  // checks the control of the terminal again.
  push(data) {
    if (this.attached() && this.mayDrive()) this.channel.push("input", {data})
  },

  // Whether what is sent now reaches the server now.
  attached() {
    return this.joined === true && userSocket().isConnected()
  },

  mayDrive() {
    return this.controller === null || this.controller === this.client
  },

  // Asks for the pane to be the size of this window's terminal area.
  claimSize() {
    if (!this.attached() || !this.mayDrive()) return
    const size = this.fit.proposeDimensions()
    if (!size || !size.cols || !size.rows) return
    if (size.cols === this.term.cols && size.rows === this.term.rows) return
    this.channel.push("resize", {cols: size.cols, rows: size.rows})
  },

  setSize(cols, rows) {
    if (cols !== this.term.cols || rows !== this.term.rows) this.term.resize(cols, rows)
    this.sizeEl.textContent = `${cols}×${rows}`
  },

  setController(controller) {
    this.controller = controller
    this.keys.enable(this.joined === true && this.mayDrive())
    this.showControl()
    if (this.mayDrive()) this.claimSize()
  },

  setClients(count) {
    this.clients = count
    this.showControl()
  },

  // The lock only matters while another window is attached, so on its own
  // a window shows no button and simply drives the terminal.
  showControl() {
    const others = this.clients - 1
    const mine = this.controller === this.client
    const theirs = this.controller !== null && !mine
    const shared = others > 0 || theirs
    this.button.hidden = !shared
    this.button.disabled = !shared

    if (!shared) {
      this.setState("Attached")
    } else if (mine) {
      this.setState("You have control")
      this.button.textContent = "Release control"
      this.button.title = "Let the other windows type and resize the terminal again"
    } else {
      if (theirs) this.setState("Watching: another window has control")
      else this.setState(others === 1 ? "Another window is attached" : "Other windows are attached")
      this.button.textContent = "Take control"
      this.button.title = "Stop the other windows typing here, and fix the terminal's size to this window"
    }
  },

  setState(text) {
    this.state = text
    if (!this.saying) this.stateEl.textContent = text
  },

  // Shows a message in place of the state for a few seconds.
  say(text) {
    clearTimeout(this.saying)
    this.stateEl.textContent = text
    this.saying = setTimeout(() => {
      this.saying = null
      this.stateEl.textContent = this.state
    }, 4000)
  },

  destroyed() {
    this.gone = true
    clearTimeout(this.resizeTimer)
    clearTimeout(this.saying)
    clearTimeout(this.copiedTimer)
    if (this.keys) this.keys.destroy()
    if (this.observer) this.observer.disconnect()
    if (this.onMouseUp) window.removeEventListener("mouseup", this.onMouseUp, true)
    if (this.channel) this.channel.leave()
    if (this.term) this.term.dispose()
  },
}
