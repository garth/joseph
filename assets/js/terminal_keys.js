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

// What text from an on-screen keyboard sends. Such a keyboard names no key
// for a letter or a digit ("Unidentified", 229), so ghostty-web passes over
// it and the text of the `beforeinput` event is all there is. A key that
// ghostty-web did handle never gets this far, because it stops the event.
export function inputData({inputType, data, isComposing}) {
  if (isComposing) return ""
  if (inputType === "insertText") return (data || "").replace(/\r?\n/g, "\r")
  if (inputType === "insertLineBreak" || inputType === "insertParagraph") return "\r"
  if (inputType === "deleteContentBackward") return "\x7f"
  return ""
}

// A finger that moves further than this is not pressing a key.
const SLOP = 12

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
// key pressed while typing is not allowed, and `touched` when a finger
// comes down.
export function touchKeys(row, {send, refused = () => {}, touched = () => {}}) {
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
    const held = new Set([...fingers.values()].filter(finger => finger.repeated || !finger.moved).map(({button}) => button))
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
    const again = () => {
      finger.repeated = true
      send(finger.button.dataset.terminalKey)
      timer = setTimeout(again, REPEAT_EVERY)
    }
    timer = setTimeout(again, REPEAT_DELAY)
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
      const button = touch.target.closest("button")
      if (!button) continue
      const finger = {button, x: touch.clientX, y: touch.clientY, moved: false, repeated: false}
      fingers.set(touch.identifier, finger)
      if (enabled && button.hasAttribute("data-terminal-repeat")) hold(finger)
    }
    mark()
  }

  const touchmove = event => {
    for (const touch of event.changedTouches) {
      const finger = fingers.get(touch.identifier)
      if (!finger || Math.hypot(touch.clientX - finger.x, touch.clientY - finger.y) <= SLOP) continue
      finger.moved = true
      // A finger that already repeats a key may drift.
      if (!finger.repeated) stop()
    }
    mark()
  }

  const touchend = event => {
    event.preventDefault()
    stop()
    for (const touch of event.changedTouches) {
      const finger = fingers.get(touch.identifier)
      fingers.delete(touch.identifier)
      if (finger && !finger.moved && !finger.repeated) press(finger.button)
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
    if (button) press(button)
  }

  row.addEventListener("touchstart", touchstart, {passive: false})
  row.addEventListener("touchmove", touchmove, {passive: true})
  row.addEventListener("touchend", touchend, {passive: false})
  row.addEventListener("touchcancel", touchcancel)
  row.addEventListener("mousedown", mousedown)
  row.addEventListener("click", click)
  window.addEventListener("blur", stop)
  document.addEventListener("visibilitychange", stop)

  return {
    // The keys keep their place while typing is not allowed. They are not
    // `disabled`: a press on a disabled button would take the focus.
    enable(on) {
      enabled = on
      for (const button of [...buttons, ctrlButton]) button.setAttribute("aria-disabled", String(!on))
      if (!on) {
        stop()
        setCtrl(false)
      }
      mark()
    },
    // Text from a keyboard, with Ctrl applied if it is on. Ctrl is for one key.
    typed(text) {
      if (!ctrl) return text
      setCtrl(false)
      return withCtrl(text)
    },
    destroy() {
      stop()
      window.removeEventListener("blur", stop)
      document.removeEventListener("visibilitychange", stop)
    },
  }
}
