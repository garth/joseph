// The keys under the terminal on a touch screen (JosephWeb.TerminalComponents):
// the ones an on-screen keyboard lacks and an agent's menu needs. This holds
// what each key sends and how the row behaves. terminal.js says whether
// typing is allowed and does the sending, as it does for a real keyboard.

const ARROWS = {up: "A", down: "B", right: "C", left: "D"}
const PLAIN = {esc: "\x1b", tab: "\t", "shift-tab": "\x1b[Z", enter: "\r"}

// Holding an arrow repeats it after a pause, as a keyboard does.
export const REPEAT_DELAY = 400
export const REPEAT_EVERY = 90

// What a real keyboard sends for a key. `application` is whether the program
// has asked for application cursor keys (DECCKM), which changes the arrows.
export function keyData(name, {application = false} = {}) {
  if (ARROWS[name]) return (application ? "\x1bO" : "\x1b[") + ARROWS[name]
  if (PLAIN[name]) return PLAIN[name]
  if (name.startsWith("ctrl-")) return withCtrl(name.slice(5))
  return ""
}

// A typed character with Ctrl held. One that has no such code, such as a
// digit, and anything longer than a character go through as they are.
export function withCtrl(text) {
  if (text === " ") return "\x00"
  if (text === "?") return "\x7f"
  return /^[@-_a-z]$/.test(text) ? String.fromCharCode(text.charCodeAt(0) & 0x1f) : text
}

// What a program is sent when the text it has been given changes from
// `sent` to `now`: a Backspace for each character after the first
// difference, and then the new text.
export function difference(sent, now) {
  const before = [...sent]
  const after = [...now]
  let same = 0
  while (same < before.length && before[same] === after[same]) same++
  return "\x7f".repeat(before.length - same) + after.slice(same).join("").replace(/\r?\n/g, "\r")
}

// Text that comes with no key press to say what it is, from an on-screen
// keyboard or an input method. Such a keyboard names no key for a letter
// ("Unidentified", 229), so ghostty-web passes over it.
//
// The text stays in ghostty-web's hidden field and the program is sent what
// changes there. The keyboard then works as in any other field: it can put
// another word in the place of the one it wrote. With an empty field Android
// tells the page nothing of the deletion, and the new word came on top of
// the old one. ghostty-web sends a composition itself, from its end alone,
// so those events are kept from it.
//
// `send` is given the text and answers whether it stands in the program as
// it does in the field. `ctrl` says whether Ctrl is on: a letter then goes
// at once, even from a keyboard that is still composing a word.
//
// The answer is a function that sends what is still being composed and
// empties the field. It is for a key that goes to the program another way,
// after which the field no longer says what is before the cursor.
export function followField(field, {send, ctrl = () => false}) {
  let sent = ""
  let composing = false

  // Emptying the field ends a composition in it, not always with an event.
  const empty = () => {
    sent = ""
    composing = false
    if (field.value) field.value = ""
  }

  const follow = () => {
    const data = difference(sent, field.value)
    sent = field.value
    // A line that has been sent off cannot be changed any more.
    if (data && (!send(data) || data.includes("\r"))) empty()
  }

  const settle = () => {
    if (composing) follow()
    empty()
  }

  // ghostty-web puts a selection in the field too, for its copy menu. That
  // was not typed, so it goes before anything is.
  const start = () => {
    if (!composing && field.value !== sent) empty()
  }

  field.addEventListener("beforeinput", event => {
    // ghostty-web's own handler would stop the field from changing.
    event.stopPropagation()
    start()
    const type = event.inputType
    if (type === "insertLineBreak" || type === "insertParagraph") {
      event.preventDefault()
      settle()
      send("\r")
    } else if (type === "deleteContentBackward" && !field.value) {
      event.preventDefault()
      send("\x7f")
    } else if (!/^(insert(Text|ReplacementText|CompositionText|FromComposition|FromDictation)$|delete)/.test(type)) {
      // A paste goes to the server by another way, and nothing is undone.
      event.preventDefault()
    }
  })
  field.addEventListener("input", () => {
    if (!composing || ctrl()) follow()
  })
  field.addEventListener("compositionstart", event => {
    event.stopPropagation()
    start()
    composing = true
  })
  field.addEventListener("compositionend", event => {
    event.stopPropagation()
    composing = false
    follow()
  })
  field.addEventListener("blur", settle)

  return settle
}

// A finger that moves further than this is not pressing a key.
const SLOP = 12

// One that moves further than this is not holding a key down either: the
// wait before an arrow repeats begins again, so that a slow scroll which
// starts on an arrow does not send it.
const STILL = 3

// Android opens the keyboard again on any touch while a field has the
// focus, so a key pressed after the keyboard was put away would bring it
// back. `quiet` stops that for the terminal's field and leaves it the
// focus, for a hardware keyboard. `loud`, for a touch on the terminal
// itself, lets the keyboard open again.
export function quiet(screen) {
  const field = document.activeElement
  if (document.documentElement.classList.contains("keyboard-open") || !screen.contains(field)) return
  field.setAttribute("inputmode", "none")
}

export function loud(screen) {
  for (const field of [screen, ...screen.querySelectorAll("[inputmode]")]) field.removeAttribute("inputmode")
}

// Runs the row. `send` is given each key's name, `refused` is called for a
// key pressed while typing is not allowed, and `touched` before any press.
// `scroll` is told how far a finger that is not pressing a key has moved.
export function touchKeys(row, {send, refused = () => {}, touched = () => {}, scroll = () => {}}) {
  const buttons = [...row.querySelectorAll("[data-terminal-key]")]
  const ctrlButton = row.querySelector("[data-terminal-ctrl]")
  // The fingers on the row, by their identifiers.
  const fingers = new Map()
  let enabled = false
  let ctrl = false
  let timer = null

  const setCtrl = on => {
    ctrl = on
    ctrlButton.setAttribute("aria-pressed", String(on))
    // Ctrl swaps some of the keys for others, in the same places.
    for (const button of buttons) {
      const when = button.dataset.terminalWhen
      if (when) button.hidden = (when === "ctrl") !== on
    }
  }

  // A stopped touch gives a button no :active, so a key under a finger is
  // marked here for app.css to light.
  const mark = () => {
    const held = new Set([...fingers.values()].filter(finger => !finger.done && !finger.moved).map(({button}) => button))
    for (const button of [...buttons, ctrlButton]) button.toggleAttribute("data-held", enabled && held.has(button))
  }

  const press = button => {
    if (!enabled) return refused()
    if (button === ctrlButton) return setCtrl(!ctrl)
    send(button.dataset.terminalKey)
    setCtrl(false)
  }

  const stop = () => {
    clearTimeout(timer)
    timer = null
  }

  const hold = finger => {
    stop()
    const again = () => {
      finger.repeated = true
      send(finger.button.dataset.terminalKey)
      timer = setTimeout(again, REPEAT_EVERY)
    }
    timer = setTimeout(again, REPEAT_DELAY)
  }

  // The fingers that are down now press nothing more. The key was meant for
  // the screen as it was when they came down.
  const forget = () => {
    stop()
    for (const finger of fingers.values()) finger.done = true
    mark()
  }

  // A page that is left, or hidden behind another app, comes back with
  // Ctrl off: the row may be out of sight by then.
  const leave = () => {
    forget()
    setCtrl(false)
  }

  // A press on a button takes the focus from the terminal, which closes the
  // keyboard. For a tap the focus moves on mousedown, but Android moves it
  // on a long press as well, with no mousedown. So the touch is stopped at
  // its start and the row works out the presses for itself. A key is sent
  // when the finger comes up, and not at all if it has moved away.
  const touchstart = event => {
    event.preventDefault()
    touched()
    stop()
    for (const touch of event.changedTouches) {
      const {identifier, clientX: x, clientY: y} = touch
      const button = touch.target.closest("button")
      const finger = {button, x, y, stillX: x, stillY: y, lastY: y, moved: false, repeated: false, done: !button}
      fingers.set(identifier, finger)
      if (enabled && button?.hasAttribute("data-terminal-repeat")) hold(finger)
    }
    mark()
  }

  // A touch that is stopped at its start does not scroll the page, so the
  // row does it for a finger that moves away.
  const touchmove = event => {
    for (const touch of event.changedTouches) {
      const finger = fingers.get(touch.identifier)
      if (!finger) continue
      const {clientX: x, clientY: y} = touch
      if (!finger.moved && Math.hypot(x - finger.x, y - finger.y) > SLOP) {
        finger.moved = true
        stop()
      } else if (timer && !finger.repeated && Math.hypot(x - finger.stillX, y - finger.stillY) > STILL) {
        finger.stillX = x
        finger.stillY = y
        hold(finger)
      }
      if (finger.moved && fingers.size === 1) scroll(finger.lastY - y)
      finger.lastY = y
    }
    mark()
  }

  // Two thumbs overlap in quick typing, so a finger that comes up first
  // presses the keys of those that came down before it. `fingers` keeps
  // them in that order.
  const touchend = event => {
    event.preventDefault()
    stop()
    for (const touch of event.changedTouches) {
      const last = fingers.get(touch.identifier)
      if (last && !last.moved && !last.done) {
        for (const finger of fingers.values()) {
          if (!finger.moved && !finger.repeated && !finger.done) press(finger.button)
          finger.done = true
          if (finger === last) break
        }
      }
      fingers.delete(touch.identifier)
    }
    mark()
  }

  const touchcancel = event => {
    stop()
    for (const touch of event.changedTouches) fingers.delete(touch.identifier)
    mark()
  }

  // A mouse, or a screen reader, which presses with a click alone.
  const mousedown = event => event.preventDefault()
  const click = event => {
    const button = event.target.closest("button")
    if (!button) return
    touched()
    press(button)
  }

  row.addEventListener("touchstart", touchstart, {passive: false})
  row.addEventListener("touchmove", touchmove, {passive: true})
  row.addEventListener("touchend", touchend, {passive: false})
  row.addEventListener("touchcancel", touchcancel)
  row.addEventListener("mousedown", mousedown)
  row.addEventListener("click", click)
  window.addEventListener("blur", leave)
  document.addEventListener("visibilitychange", leave)

  return {
    // The keys keep their place while typing is not allowed. They are not
    // `disabled`: a press on a disabled button would take the focus.
    enable(on) {
      if (on !== enabled) forget()
      enabled = on
      for (const button of [...buttons, ctrlButton]) button.setAttribute("aria-disabled", String(!on))
      if (!on) setCtrl(false)
      mark()
    },
    ctrl: () => ctrl,
    // Text from a keyboard, with Ctrl applied if it is on. Ctrl is for one key.
    typed(text) {
      if (!ctrl) return text
      setCtrl(false)
      return withCtrl(text)
    },
    destroy() {
      stop()
      window.removeEventListener("blur", leave)
      document.removeEventListener("visibilitychange", leave)
    },
  }
}
