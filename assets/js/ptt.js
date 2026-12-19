// Push-to-talk: hold a key, or a button the Android app hears, to dictate
// into the message box, and let go to stop (issue #114). It drives the
// same Dictation hook as the microphone button (assets/js/dictation.js).
//
// The key is chosen on each device, in the settings ("Push-to-talk on
// this device", the PushToTalkSetting hook below), and kept in this
// browser's localStorage. It is off until one is chosen. The settings
// suggest one that depends on the device (suggestedKey): Right Option on a
// Mac, Right Control on other computers, and Volume down in the Android
// app. None of those types anything or does anything in the page or the
// browser when it is pressed alone, and a right-hand modifier counts only
// once it has been held alone for MODIFIER_HOLD_MS, so that the same key
// with another is still a shortcut. Enter, Space and the keys
// that type a character can never be chosen, and of the modifier keys only
// the right-hand ones can, by their KeyboardEvent.code (keyName), so that
// the left-hand ones are left for shortcuts.
//
// While the key is held:
//   - the first keydown (for a right-hand modifier, MODIFIER_HOLD_MS
//     after it) starts a dictation, or takes over one that a tap on the
//     microphone started, and the keyup stops it;
//   - the keyboard's own repeats change nothing;
//   - the key goes no further than this page: it types nothing in the
//     box, and on a session page the terminal never sees it;
//   - the window losing focus, or the page being hidden, counts as letting
//     go, since no keyup will come. That goes for a key the app caught as
//     well: the notification shade can take the focus without the app
//     pausing, and the key's release then goes to the shade;
//   - a keyup is still ours when the message box went while the key was
//     held, so that the next press is a press.
// A press does nothing while something is open over the page (a modal
// dialog, an overlay, the phone's menu), and a key event a script made up
// is never a press. Escape still throws a dictation away, and nothing is
// sent unless the user sends it.
//
// Some keys never reach a page in Android's WebView: the volume keys and
// a wired headset's button. In the app those can be chosen too, and the
// page tells the app which (`ptt-key`), so the app catches it and says
// `ptt` with down true or false. The app's other buttons (a Flic, later)
// use the same message, each with a source of its own, so they all drive
// the dictation in the same way (assets/js/android.js lists the messages).
// Versions of the app before 0.3.0 have the same name in the browser's
// name for itself but catch nothing, so the app's keys are offered only
// from 0.3.0 on, and only when the app gave the page its bridge
// (appCatchesKeys).
//
// The pure parts (chosenKey, keyEvent, holdEdge) are tested in node, in
// assets/test/ptt.test.mjs. The rest listens on the page.

import {onApp, tellApp} from "./android.js"
import {viewers} from "./viewers.js"

// Where the choice is kept, in this browser.
export const KEY_SETTING = "joseph:ptt-key"
export const OFF = "off"

// The right-hand modifier keys, which are named by their KeyboardEvent.code
// (a modifier's key name, "Alt", is the same for both sides). Held alone
// none of them does anything in a browser, and the right-hand ones are
// seldom used in shortcuts.
export const RIGHT_MODIFIERS = ["AltRight", "MetaRight", "ControlRight"]

// The name a key event goes by here: the code for a right-hand modifier,
// and the key name for anything else.
export const keyName = ({key, code}) => (RIGHT_MODIFIERS.includes(code) ? code : key)

// The keys the settings offer, by keyName. Those marked `app` are the
// Android app's to catch, and are offered only there; `mac` ones only on a
// Mac, and `notMac` ones only elsewhere. `macLabel` is the name a Mac's
// keyboard gives the key. Right Command is not offered elsewhere, because
// Windows opens the Start menu when the Windows key is let go, and a
// MacBook has no right Control. F1 to F12 are not offered: a browser gives
// most of them a meaning (F5 reloads), and a Mac sends them only with Fn.
export const KEYS = [
  {key: "AltRight", label: "Right Alt", macLabel: "Right Option"},
  {key: "MetaRight", label: "Right Command", mac: true},
  {key: "ControlRight", label: "Right Control", notMac: true},
  {key: "F13", label: "F13"},
  {key: "F14", label: "F14"},
  {key: "F15", label: "F15"},
  {key: "ScrollLock", label: "Scroll Lock"},
  {key: "Pause", label: "Pause"},
  {key: "PageDown", label: "Page Down"},
  {key: "PageUp", label: "Page Up"},
  {key: "MediaPlayPause", label: "Play/Pause (a media key)"},
  {key: "VolumeDown", label: "Volume down", app: true},
  {key: "VolumeUp", label: "Volume up", app: true},
  {key: "HeadsetHook", label: "A wired headset's button", app: true},
]

// The names the app catches. The app keeps the same list (PushToTalk.kt).
export const APP_KEYS = KEYS.filter(k => k.app).map(k => k.key)

// Whether this is a Mac (or an iPad, which says it is one and has the same
// keys on its keyboards).
export const onMac = (platform = globalThis.navigator?.platform || "") => /^Mac/.test(platform)

// The key the settings suggest on this device. None is in use until the
// user chooses one: Volume down and the right-hand modifiers all have
// other uses (the volume, shortcuts), and a press meant for one of those
// must not open the microphone on a device where nobody asked for
// push-to-talk.
export const suggestedKey = ({app = false, mac = false} = {}) =>
  app ? "VolumeDown" : mac ? "AltRight" : "ControlRight"

// The keys the settings offer on this device, with their labels there.
export function keysFor({app = false, mac = false} = {}) {
  const suggested = suggestedKey({app, mac})
  return KEYS.filter(k => (app || !k.app) && (mac || !k.mac) && (!mac || !k.notMac)).map(k => {
    const label = (mac && k.macLabel) || k.label
    return {key: k.key, label: k.key === suggested ? `${label} (suggested)` : label}
  })
}

// The first version of the Android app that catches them
// (android/app/build.gradle.kts has its versionName).
const APP_KEYS_SINCE = [0, 3, 0]

// Whether the page is shown by an app that catches APP_KEYS, by the
// version the app adds to the browser's name for itself, and by the
// bridge it gives the page (`bridge`, window.JosephAndroid): the app sets
// that up only where its WebView supports WEB_MESSAGE_LISTENER
// (MainActivity.configure), and without it the app cannot be told which
// key to catch.
export function appCatchesKeys(agent = navigator.userAgent, bridge = globalThis.window?.JosephAndroid) {
  if (!bridge) return false
  const found = /\bJosephAndroid\/(\d+)\.(\d+)\.(\d+)\b/.exec(agent)
  if (!found) return false
  const version = found.slice(1).map(Number)
  for (let i = 0; i < version.length; i++) {
    if (version[i] !== APP_KEYS_SINCE[i]) return version[i] > APP_KEYS_SINCE[i]
  }
  return true
}

// Keys that may never be chosen: they type, move the focus, end or undo
// something, or are only held with another key.
const NEVER = new Set([
  "Enter",
  // Old names for Space and Escape.
  "Spacebar",
  "Esc",
  "Tab",
  "Escape",
  "Backspace",
  "Delete",
  "Shift",
  "Control",
  "Alt",
  "AltGraph",
  "Meta",
  "OS",
  "Super",
  "Hyper",
  "Fn",
  "FnLock",
  "CapsLock",
  "NumLock",
  "Unidentified",
  "Dead",
  "Process",
  "Compose",
])

// Whether a key may be chosen. A key that types a character has a name
// one character long (" " is Space), so none of those can be.
export const usableKey = key =>
  typeof key === "string" && key.length > 1 && key.length <= 32 && /^[A-Za-z0-9]+$/.test(key) && !NEVER.has(key)

// The key in use: what was stored. Off is null, and so are nothing stored,
// anything that may not be chosen (a stored value someone edited) and a
// key only the app catches, outside the app.
export function chosenKey(stored, {app = false} = {}) {
  if (stored === null || stored === undefined) return null
  if (stored === OFF || !usableKey(stored)) return null
  if (APP_KEYS.includes(stored) && !app) return null
  return stored
}

// How long a right-hand modifier must be held alone before it counts as
// push-to-talk. A key pressed with it before then (Right Control+C in the
// terminal, a Right Option chord on a Mac), a click or a turn of the
// wheel makes it a shortcut instead, and so does another modifier held
// when it went down (Shift, then Right Control). It then does nothing
// more until it is let go. Other keys press at once.
export const MODIFIER_HOLD_MS = 250

// Whether the chosen key waits MODIFIER_HOLD_MS before it presses.
export const waits = key => RIGHT_MODIFIERS.includes(key)

// What to do with an event. `type` is a key event's type, "blur" when the
// page lost the key, "timer" when MODIFIER_HOLD_MS has passed, or
// "pointer" for a click or a wheel turn. `chosen` is the key in use (or
// null), and `hold` where its hold stands. `alone` is false for a keydown
// of a right-hand modifier while another modifier is already held, which
// makes it a shortcut at once (Shift, then Right Control):
//   null       not held
//   "waiting"  a right-hand modifier is down, not yet for long enough
//   "held"     push-to-talk is held
//   "chord"    the modifier went with another key: a shortcut
// Answers an action and the hold after:
//   "press"    push-to-talk starts
//   "release"  it came up, or the page lost it: push-to-talk stops
//   "wait"     a right-hand modifier went down: wait MODIFIER_HOLD_MS
//   "cancel"   it came up, or the page lost it, before then: forget it
//   "chord"    another key, a click or a wheel turn while it waited: forget
//              it, and let the other one be
//   "swallow"  the key is ours but changes nothing (a repeat): the page
//              must not see it
//   "pass"     not ours: let it be
// The page sees nothing of the chosen key from its keydown to its keyup,
// shortcut or not, so that it never sees half of a press.
// A repeat with nothing held is the page's: its keydown went to the page
// (something was open over it, or no box could take it), and so do its
// other repeats and its keyup.
export function keyEvent({type, key, repeat = false, chosen, hold = null, alone = true}) {
  if (type === "blur") {
    if (hold === "held") return {action: "release", hold: null}
    if (hold === "waiting") return {action: "cancel", hold: null}
    return {action: "pass", hold: null}
  }
  if (type === "timer") return hold === "waiting" ? {action: "press", hold: "held"} : {action: "pass", hold}
  const ours = chosen && key === chosen
  if (type === "pointer" || (type === "keydown" && !ours)) {
    return hold === "waiting" ? {action: "chord", hold: "chord"} : {action: "pass", hold}
  }
  if (!ours) return {action: "pass", hold}
  if (type === "keydown") {
    if (hold) return {action: "swallow", hold}
    if (repeat) return {action: "pass", hold: null}
    if (!waits(key)) return {action: "press", hold: "held"}
    return alone ? {action: "wait", hold: "waiting"} : {action: "swallow", hold: "chord"}
  }
  if (type === "keyup") {
    if (hold === "held") return {action: "release", hold: null}
    if (hold === "waiting") return {action: "cancel", hold: null}
    if (hold === "chord") return {action: "swallow", hold: null}
    return {action: "pass", hold: null}
  }
  return {action: "pass", hold}
}

// What a press or a release from `source` does to the dictation, given its
// state and the source that holds it now (`owner`, or null). Answers an
// action for the Dictation hook and the owner after:
//   "start"              start a dictation, held from now on
//   "take"               a dictation is starting or running, started by a
//                        tap: it is held from now on, and letting go stops it
//   "stop"               stop it, and transcribe what was said
//   "stopWhenListening"  let go while the microphone is still opening:
//                        stop as soon as it is open
//   "none"               nothing
// A second source pressed while one holds the dictation changes nothing,
// and only the owner's release stops it.
export function holdEdge({edge, source, state, owner}) {
  if (edge === "down") {
    if (state === "idle" || state === "error") return {action: "start", owner: source}
    if ((state === "starting" || state === "listening") && !owner) return {action: "take", owner: source}
    return {action: "none", owner}
  }
  if (source !== owner) return {action: "none", owner}
  if (state === "listening") return {action: "stop", owner: null}
  if (state === "starting") return {action: "stopWhenListening", owner: null}
  return {action: "none", owner: null}
}

// The sources the app may name in a `ptt` message. Any other is not
// acted on (null).
const APP_SOURCES = new Set(["key", "flic", "headset", "media"])
export const appSource = source => (APP_SOURCES.has(source) ? `app-${source}` : null)

// Whether a press the app sent counts: only while push-to-talk is on
// (`chosen`) and the settings are not waiting for a key (`capturing`). A
// key the app caught ("key") counts only while it is the one chosen,
// because the app hears a new choice a moment after the page makes it and
// can send a press of the old key in between. The app names the key it
// caught (`key`) from 0.3.1 on; an older app names none, and its press
// then counts while any of the app's keys is chosen. A release always
// goes through, so that nothing stays held.
export const appPress = ({source, key, chosen, capturing}) =>
  APP_SOURCES.has(source) &&
  !!chosen &&
  !capturing &&
  (source !== "key" || (APP_KEYS.includes(chosen) && (typeof key !== "string" || key === chosen)))

// The rest is the page's side: one listener for the whole page, whichever
// message boxes are on it.

// A choice that could not be stored (local storage full, or refused) is
// kept here instead, so that it still holds on this page: Off must turn
// the key off even then. The choice stored before is taken away, so that
// after a reload the key is off rather than back to the old one. Another
// tab's change to the stored one wins.
let unstored

const stored = () => {
  if (unstored !== undefined) return unstored
  try {
    return window.localStorage.getItem(KEY_SETTING)
  } catch (_error) {
    return null
  }
}

// The key in use on this device, as the settings show it ("off" for none).
export const currentKey = () => chosenKey(stored(), device()) || OFF

// What the choice of keys depends on, on this device.
const device = () => ({app: appCatchesKeys(), mac: onMac()})

export function saveKey(key) {
  const value = key === OFF || usableKey(key) ? key : OFF
  try {
    window.localStorage.setItem(KEY_SETTING, value)
    unstored = undefined
  } catch (_error) {
    unstored = value
    try {
      window.localStorage.removeItem(KEY_SETTING)
    } catch (_error) {}
  }
  refresh()
}

// The Dictation hooks on the page (the message boxes' microphones).
const hooks = new Set()
let chosen = null
// Where the chosen key's hold stands (keyEvent), and the timer of a
// right-hand modifier that waits.
let hold = null
let timer = null
// The hook the held key (or an app button) started or took, which its
// release goes to, whichever box has the focus by then.
const holders = new Map()
let installed = false
// While the settings wait for a key to be pressed, it goes to them.
let capture = null

// Whether something is open over the page: a modal dialog (a viewer, the
// confirm dialog), or a layer on the viewers stack (a header overlay, the
// phone's menu, the topic list). The message boxes are behind it then.
function covered() {
  if (viewers.anyOpen()) return true
  try {
    return document.querySelector("dialog:modal") !== null
  } catch (_error) {
    // A browser that does not know :modal.
    return document.querySelector("dialog[open]") !== null
  }
}

// The box a press goes to: the one with the focus, or else the first one
// on screen. None while something is open over the page.
function target() {
  if (covered()) return null
  const all = [...hooks].filter(hook => hook.el.isConnected)
  const focused = all.find(hook => {
    const box = hook.box()
    return box && (box === document.activeElement || box.contains(document.activeElement))
  })
  return focused || all.find(hook => hook.el.getClientRects().length > 0) || null
}

// Answers whether a box took the press.
function press(source) {
  const hook = target()
  if (!hook) return false
  holders.set(source, hook)
  hook.holdDown(source)
  return true
}

function release(source) {
  const hook = holders.get(source)
  holders.delete(source)
  if (hook && hooks.has(hook)) hook.holdUp(source)
}

// The app catches only a key it was told about, and only while a message
// box is on the page.
function tellAppKey() {
  if (!appCatchesKeys()) return
  const key = hooks.size > 0 && APP_KEYS.includes(chosen) ? chosen : null
  tellApp({type: "ptt-key", key})
}

function stopTimer() {
  window.clearTimeout(timer)
  timer = null
}

function refresh() {
  const next = chosenKey(stored(), device())
  if (next !== chosen && hold) {
    if (hold === "held") release("key")
    stopTimer()
    hold = null
  }
  chosen = next
  tellAppKey()
}

// The KeyboardEvent flag that push-to-talk's own key sets on every other
// key while it is held ("ctrlKey" for Right Control), or null. The message
// box reads it, so that Enter pressed while dictating with Right Control
// is not Ctrl+Enter, which sends.
const FLAGS = {ControlRight: "ctrlKey", AltRight: "altKey", MetaRight: "metaKey"}
export function heldFlag() {
  return hold === "held" ? FLAGS[chosen] || null : null
}

// The left-hand modifiers held now, as this page heard them: a key
// event's flags cannot tell Left Control from Right Control.
const lefts = new Set()
const LEFT_OF = {ControlRight: "ControlLeft", AltRight: "AltLeft", MetaRight: "MetaLeft"}
const MODIFIER_FLAGS = ["shiftKey", "ctrlKey", "altKey", "metaKey"]

// Whether a keydown of a right-hand modifier came with no other modifier
// held. Windows sends AltGr (Right Alt on many layouts) with the Control
// flag set, which is not another key.
function alone(event) {
  const name = keyName(event)
  if (lefts.has(LEFT_OF[name])) return false
  return !MODIFIER_FLAGS.some(
    flag => flag !== FLAGS[name] && event[flag] && !(flag === "ctrlKey" && event.key === "AltGraph")
  )
}

function heard(event) {
  if (!Object.values(LEFT_OF).includes(event.code)) return
  if (event.type === "keydown") lefts.add(event.code)
  else lefts.delete(event.code)
}

// Acts on what keyEvent answered for anything but a key event (those are
// onKey's), and answers it.
function step(type) {
  const {action, hold: next} = keyEvent({type, chosen, hold})
  hold = next
  // A box gone, or something opened over the page, while the modifier
  // waited: it is nothing now, until it is let go.
  if (action === "press" && !press("key")) hold = "chord"
  if (action === "release") release("key")
  if (action === "cancel" || action === "chord") stopTimer()
  return action
}

function onKey(event) {
  // A key event a script made up is not the user's press.
  if (!event.isTrusted) return
  heard(event)
  if (capture && event.type === "keydown") {
    const take = capture
    const name = keyName(event)
    if (event.key === "Escape") {
      capture = null
      take(null)
    } else if (usableKey(name) && !event.repeat) {
      capture = null
      take(name)
    } else {
      return
    }
    event.preventDefault()
    event.stopImmediatePropagation()
    return
  }
  // With no message box the key is the page's, unless it went down while
  // there was one: its keyup is ours, or the next press would be taken
  // for a repeat.
  if (hooks.size === 0 && !hold) return
  const {action, hold: next} = keyEvent({
    type: event.type,
    key: keyName(event),
    repeat: event.repeat,
    chosen,
    hold,
    alone: event.type !== "keydown" || alone(event),
  })
  // A press no box can take (something is open over the page, or no box
  // is on screen) is left to the page.
  if (action === "press" && !press("key")) return
  if (action === "wait" && !target()) return
  hold = next
  if (action === "pass") return
  if (action === "chord") {
    stopTimer()
    return
  }
  event.preventDefault()
  event.stopImmediatePropagation()
  if (action === "wait") timer = window.setTimeout(() => step("timer"), MODIFIER_HOLD_MS)
  if (action === "cancel") stopTimer()
  if (action === "release") release("key")
}

function lost() {
  lefts.clear()
  step("blur")
  // A key the app caught is let go too. The app does the same when its
  // window loses the focus (MainActivity.onWindowFocusChanged), so the
  // release it may send after this changes nothing.
  release(appSource("key"))
}

// A click or a turn of the wheel while a right-hand modifier waits makes
// it a shortcut (Ctrl+click, Ctrl+wheel).
function pointer() {
  if (hold === "waiting") step("pointer")
}

function install() {
  if (installed) return
  installed = true
  // On the window and in the capture phase, so that nothing on the page
  // (the terminal, the box) sees the key first.
  window.addEventListener("keydown", onKey, true)
  window.addEventListener("keyup", onKey, true)
  window.addEventListener("blur", lost)
  window.addEventListener("pointerdown", pointer, true)
  window.addEventListener("wheel", pointer, {capture: true, passive: true})
  document.addEventListener("visibilitychange", () => {
    if (document.visibilityState === "hidden") lost()
  })
  // Another tab of this browser changed the key.
  window.addEventListener("storage", event => {
    if (event.key !== KEY_SETTING) return
    unstored = undefined
    refresh()
  })
  onApp("ptt", message => {
    const source = appSource(message.source)
    if (!source) return
    if (message.down === true) {
      if (appPress({source: message.source, key: message.key, chosen, capturing: capture !== null})) press(source)
    } else if (message.down === false) {
      release(source)
    }
  })
  chosen = chosenKey(stored(), device())
}

// A Dictation hook was mounted, or destroyed.
export function holdMounted(hook) {
  install()
  const first = hooks.size === 0
  hooks.add(hook)
  if (first) tellAppKey()
}

export function holdDestroyed(hook) {
  hooks.delete(hook)
  for (const [source, held] of holders) if (held === hook) holders.delete(source)
  if (hooks.size === 0) tellAppKey()
}

// The settings wait for the next key that may be chosen, and `callback`
// gets it, or null after Escape. A second call replaces the first.
export function captureKey(callback) {
  install()
  capture = callback
  return () => {
    if (capture === callback) capture = null
  }
}

// The section in the settings overlay, JosephWeb.SettingsComponent's
// #push-to-talk. The server draws it only when dictation is set up, and
// this hook fills its list, since the keys are known here and some are
// offered only in the app.
export const PushToTalkSetting = {
  mounted() {
    this.select = this.el.querySelector("[data-ptt-key]")
    this.other = this.el.querySelector("[data-ptt-other]")
    this.state = this.el.querySelector("[data-ptt-state]")
    this.select.addEventListener("change", () => {
      saveKey(this.select.value)
      this.show()
    })
    this.other.addEventListener("click", () => {
      this.stopCapture?.()
      this.state.textContent = "Press the key or button you want to use, or Escape to keep the one you have."
      this.stopCapture = captureKey(key => {
        this.stopCapture = null
        if (key) saveKey(key)
        this.show()
      })
    })
    this.onStorage = event => event.key === KEY_SETTING && this.show()
    window.addEventListener("storage", this.onStorage)
    this.show()
  },

  updated() {
    this.show()
  },

  destroyed() {
    this.stopCapture?.()
    window.removeEventListener("storage", this.onStorage)
  },

  show() {
    const key = currentKey()
    const options = [{key: OFF, label: "Off"}, ...keysFor(device())]
    if (key !== OFF && !options.some(o => o.key === key)) options.push({key, label: key})
    this.select.replaceChildren(
      ...options.map(({key: value, label}) => {
        const option = document.createElement("option")
        option.value = value
        option.textContent = label
        return option
      })
    )
    this.select.value = key
    this.state.textContent =
      key === OFF
        ? "Push-to-talk is off on this device."
        : `Hold ${options.find(o => o.key === key).label.replace(" (suggested)", "")} to dictate, and let go to stop.`
  },
}
