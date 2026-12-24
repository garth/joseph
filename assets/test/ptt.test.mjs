// Tests for the pure parts of assets/js/ptt.js: which key is in use, what
// each key event does, and what a press or a release does to a dictation.
//
// Run with: node --test assets/test/
import {test} from "node:test"
import assert from "node:assert/strict"
import {
  APP_KEYS,
  KEYS,
  appCatchesKeys,
  appPress,
  appSource,
  chosenKey,
  holdEdge,
  keyEvent,
  keyName,
  keysFor,
  onMac,
  suggestedKey,
  usableKey,
  waits,
} from "../js/ptt.js"

test("with nothing stored push-to-talk is off", () => {
  // A key held for push-to-talk would otherwise take presses meant for
  // something else (Volume down, Right Control in a shortcut) before the
  // user ever chose it.
  assert.equal(chosenKey(null), null)
  assert.equal(chosenKey(undefined), null)
  assert.equal(chosenKey(null, {mac: true}), null)
  assert.equal(chosenKey(null, {app: true}), null)
})

test("each device suggests a key it offers, and marks it", () => {
  assert.equal(suggestedKey({}), "ControlRight")
  assert.equal(suggestedKey({mac: true}), "AltRight")
  assert.equal(suggestedKey({app: true}), "VolumeDown")
  assert.equal(suggestedKey({app: true, mac: true}), "VolumeDown")
  for (const device of [{}, {mac: true}, {app: true}]) {
    const offered = keysFor(device)
    const suggested = offered.find(k => k.key === suggestedKey(device))
    assert.ok(suggested, JSON.stringify(device))
    assert.match(suggested.label, /\(suggested\)$/)
    assert.equal(offered.filter(k => k.label.includes("(suggested)")).length, 1)
  }
})

test("a Mac is offered its own keys by their Mac names, and no right Control", () => {
  const mac = keysFor({mac: true})
  assert.ok(mac.some(k => k.key === "AltRight" && k.label === "Right Option (suggested)"))
  assert.ok(mac.some(k => k.key === "MetaRight" && k.label === "Right Command"))
  assert.ok(!mac.some(k => k.key === "ControlRight"))
  const other = keysFor({})
  assert.ok(other.some(k => k.key === "AltRight" && k.label === "Right Alt"))
  assert.ok(!other.some(k => k.key === "MetaRight"))
  assert.ok(!other.some(k => k.app))
  // F1 to F12 mean something to a browser, and a Mac sends them only with Fn.
  for (const device of [{}, {mac: true}, {app: true}]) {
    assert.ok(!keysFor(device).some(k => /^F([1-9]|1[0-2])$/.test(k.key)))
  }
})

test("a Mac (or an iPad) is told by its platform", () => {
  assert.equal(onMac("MacIntel"), true)
  assert.equal(onMac("Linux x86_64"), false)
  assert.equal(onMac("Win32"), false)
  assert.equal(onMac(""), false)
})

test("a right-hand modifier goes by its code, the left-hand one and other keys by their name", () => {
  assert.equal(keyName({key: "Alt", code: "AltRight"}), "AltRight")
  assert.equal(keyName({key: "AltGraph", code: "AltRight"}), "AltRight")
  assert.equal(keyName({key: "Meta", code: "MetaRight"}), "MetaRight")
  assert.equal(keyName({key: "Control", code: "ControlRight"}), "ControlRight")
  assert.equal(keyName({key: "Alt", code: "AltLeft"}), "Alt")
  assert.equal(keyName({key: "Control", code: "ControlLeft"}), "Control")
  assert.equal(keyName({key: "a", code: "KeyA"}), "a")
  assert.equal(keyName({key: "F13", code: "F13"}), "F13")
  // So the left-hand ones can never be chosen.
  assert.equal(usableKey(keyName({key: "Alt", code: "AltLeft"})), false)
})

test("off is no key at all", () => {
  assert.equal(chosenKey("off"), null)
})

test("Enter, Space and keys that type can never be chosen", () => {
  for (const key of ["Enter", " ", "Spacebar", "a", "A", "1", "é", "Tab", "Escape", "Esc", "Backspace", "Shift", "Unidentified"]) {
    assert.equal(usableKey(key), false, key)
    assert.equal(chosenKey(key), null, key)
  }
})

test("a stored value someone edited is not used", () => {
  assert.equal(chosenKey("<img src=x>"), null)
  assert.equal(chosenKey("F".repeat(40)), null)
  assert.equal(chosenKey(""), null)
})

test("every key the settings offer may be chosen, and none is Enter or Space", () => {
  for (const {key} of KEYS) assert.equal(usableKey(key), true, key)
  assert.equal(chosenKey("PageDown"), "PageDown")
  assert.equal(chosenKey("MediaPlayPause"), "MediaPlayPause")
})

test("a key only the Android app can catch is used only in the app", () => {
  assert.deepEqual(APP_KEYS, ["VolumeDown", "VolumeUp", "HeadsetHook"])
  assert.equal(chosenKey("VolumeDown"), null)
  assert.equal(chosenKey("VolumeDown", {app: true}), "VolumeDown")
  assert.equal(chosenKey("F13", {app: true}), "F13")
})

test("only an app from 0.3.0 on catches keys for the page", () => {
  const agent = version => `Mozilla/5.0 (Linux; Android 17; wv) Chrome/140 JosephAndroid/${version}`
  const bridge = {postMessage() {}}
  assert.equal(appCatchesKeys("Mozilla/5.0 (X11; Linux x86_64) Chrome/140", bridge), false)
  assert.equal(appCatchesKeys(agent("0.1.0"), bridge), false)
  assert.equal(appCatchesKeys(agent("0.2.0"), bridge), false)
  assert.equal(appCatchesKeys(agent("0.2.9"), bridge), false)
  assert.equal(appCatchesKeys(agent("0.3.0"), bridge), true)
  assert.equal(appCatchesKeys(agent("0.10.0"), bridge), true)
  assert.equal(appCatchesKeys(agent("1.0.0"), bridge), true)
  assert.equal(appCatchesKeys(agent("junk"), bridge), false)
})

test("an app whose WebView has no bridge to the page catches no keys", () => {
  // MainActivity sets up window.JosephAndroid only where the WebView
  // supports WEB_MESSAGE_LISTENER, so a new enough app can still lack it.
  const agent = "Mozilla/5.0 (Linux; Android 17; wv) Chrome/140 JosephAndroid/0.3.0"
  assert.equal(appCatchesKeys(agent, undefined), false)
  assert.equal(appCatchesKeys(agent, null), false)
})

const key = {key: "F13", chosen: "F13"}

test("the first keydown presses and the keyup releases", () => {
  assert.deepEqual(keyEvent({...key, type: "keydown", hold: null}), {action: "press", hold: "held"})
  assert.deepEqual(keyEvent({...key, type: "keyup", hold: "held"}), {action: "release", hold: null})
})

test("the keyboard's repeats are swallowed and change nothing", () => {
  assert.deepEqual(keyEvent({...key, type: "keydown", repeat: true, hold: "held"}), {action: "swallow", hold: "held"})
  // A second keydown with no repeat flag (some keyboards) is a repeat too.
  assert.deepEqual(keyEvent({...key, type: "keydown", hold: "held"}), {action: "swallow", hold: "held"})
})

test("a repeat with nothing held is the page's, and so is its keyup", () => {
  // Review of #229, finding 10: with a dialog open the first keydown went
  // to the page, and the repeats after it and the keyup were swallowed.
  // The same goes for a key the page lost and hears again.
  assert.deepEqual(keyEvent({...key, type: "keydown", repeat: true, hold: null}), {action: "pass", hold: null})
  assert.deepEqual(keyEvent({...key, type: "keyup", hold: null}), {action: "pass", hold: null})
  assert.deepEqual(keyEvent({type: "keydown", key: "ControlRight", chosen: "ControlRight", repeat: true}), {
    action: "pass",
    hold: null,
  })
})

test("a keyup with no keydown before it is the page's, not a release", () => {
  // Its keydown went to the page: something was open over it, or no
  // message box was there.
  assert.deepEqual(keyEvent({...key, type: "keyup", hold: null}), {action: "pass", hold: null})
})

test("other keys, and every key while push-to-talk is off, pass", () => {
  assert.deepEqual(keyEvent({type: "keydown", key: "Enter", chosen: "F13", hold: null}), {action: "pass", hold: null})
  assert.deepEqual(keyEvent({type: "keydown", key: "a", chosen: "F13", hold: "held"}), {action: "pass", hold: "held"})
  assert.deepEqual(keyEvent({type: "keydown", key: "F13", chosen: null, hold: null}), {action: "pass", hold: null})
})

test("losing the window or the page while the key is held is a release", () => {
  assert.deepEqual(keyEvent({type: "blur", hold: "held"}), {action: "release", hold: null})
  assert.deepEqual(keyEvent({type: "blur", hold: null}), {action: "pass", hold: null})
  assert.deepEqual(keyEvent({type: "blur", hold: "waiting"}), {action: "cancel", hold: null})
  assert.deepEqual(keyEvent({type: "blur", hold: "chord"}), {action: "pass", hold: null})
})

const control = {key: "ControlRight", chosen: "ControlRight"}

test("a right-hand modifier presses only once it has been held alone a while", () => {
  assert.deepEqual(keyEvent({...control, type: "keydown", hold: null}), {action: "wait", hold: "waiting"})
  assert.deepEqual(keyEvent({...control, type: "keydown", repeat: true, hold: "waiting"}), {
    action: "swallow",
    hold: "waiting",
  })
  assert.deepEqual(keyEvent({type: "timer", chosen: "ControlRight", hold: "waiting"}), {action: "press", hold: "held"})
  assert.deepEqual(keyEvent({...control, type: "keyup", hold: "held"}), {action: "release", hold: null})
  // A timer left over after the hold ended does nothing.
  assert.deepEqual(keyEvent({type: "timer", chosen: "ControlRight", hold: null}), {action: "pass", hold: null})
})

test("a right-hand modifier let go before then is nothing", () => {
  assert.deepEqual(keyEvent({...control, type: "keyup", hold: "waiting"}), {action: "cancel", hold: null})
})

test("a right-hand modifier with another key is a shortcut, not push-to-talk", () => {
  // Right Control+C in the terminal, or a Right Option chord on a Mac.
  assert.deepEqual(keyEvent({type: "keydown", key: "c", chosen: "ControlRight", hold: "waiting"}), {
    action: "chord",
    hold: "chord",
  })
  assert.deepEqual(keyEvent({type: "keyup", key: "c", chosen: "ControlRight", hold: "chord"}), {
    action: "pass",
    hold: "chord",
  })
  // Its own repeats and its keyup stay out of the page, as its keydown did.
  assert.deepEqual(keyEvent({...control, type: "keydown", repeat: true, hold: "chord"}), {action: "swallow", hold: "chord"})
  assert.deepEqual(keyEvent({type: "timer", chosen: "ControlRight", hold: "chord"}), {action: "pass", hold: "chord"})
  assert.deepEqual(keyEvent({...control, type: "keyup", hold: "chord"}), {action: "swallow", hold: null})
})

test("a right-hand modifier pressed while another modifier is held is a shortcut at once", () => {
  // Review of #229, finding 6: Shift held, then Right Control. Only keys
  // pressed after it made it a shortcut.
  assert.deepEqual(keyEvent({...control, type: "keydown", hold: null, alone: false}), {action: "swallow", hold: "chord"})
  assert.deepEqual(keyEvent({type: "timer", chosen: "ControlRight", hold: "chord"}), {action: "pass", hold: "chord"})
  assert.deepEqual(keyEvent({...control, type: "keyup", hold: "chord"}), {action: "swallow", hold: null})
  // A key that does not wait is pressed whatever is held with it.
  assert.deepEqual(keyEvent({...key, type: "keydown", hold: null, alone: false}), {action: "press", hold: "held"})
})

test("a click or a wheel turn while a right-hand modifier waits is a shortcut too", () => {
  assert.deepEqual(keyEvent({type: "pointer", chosen: "ControlRight", hold: "waiting"}), {action: "chord", hold: "chord"})
  assert.deepEqual(keyEvent({type: "pointer", chosen: "ControlRight", hold: "held"}), {action: "pass", hold: "held"})
})

test("keys pressed once push-to-talk is held go to the page", () => {
  // Shift+Enter for a new line while dictating, say.
  assert.deepEqual(keyEvent({type: "keydown", key: "Enter", chosen: "ControlRight", hold: "held"}), {
    action: "pass",
    hold: "held",
  })
})

test("only a right-hand modifier waits", () => {
  assert.equal(waits("ControlRight"), true)
  assert.equal(waits("AltRight"), true)
  assert.equal(waits("MetaRight"), true)
  assert.equal(waits("F13"), false)
  assert.equal(waits("VolumeDown"), false)
})

test("a press with no dictation running starts one, held by its source", () => {
  assert.deepEqual(holdEdge({edge: "down", source: "key", state: "idle", owner: null}), {action: "start", owner: "key"})
  assert.deepEqual(holdEdge({edge: "down", source: "key", state: "error", owner: null}), {action: "start", owner: "key"})
})

test("letting go while listening stops, and while the microphone opens stops once it is open", () => {
  assert.deepEqual(holdEdge({edge: "up", source: "key", state: "listening", owner: "key"}), {action: "stop", owner: null})
  assert.deepEqual(holdEdge({edge: "up", source: "key", state: "starting", owner: "key"}), {
    action: "stopWhenListening",
    owner: null,
  })
})

test("a press takes over a dictation a tap started, and its release stops it", () => {
  for (const state of ["starting", "listening"]) {
    assert.deepEqual(holdEdge({edge: "down", source: "key", state, owner: null}), {action: "take", owner: "key"})
  }
  assert.deepEqual(holdEdge({edge: "up", source: "key", state: "listening", owner: "key"}), {action: "stop", owner: null})
})

test("a second source changes nothing while the first holds the dictation", () => {
  const held = {state: "listening", owner: "key"}
  assert.deepEqual(holdEdge({...held, edge: "down", source: "app-flic"}), {action: "none", owner: "key"})
  assert.deepEqual(holdEdge({...held, edge: "up", source: "app-flic"}), {action: "none", owner: "key"})
  assert.deepEqual(holdEdge({...held, edge: "up", source: "key"}), {action: "stop", owner: null})
})

test("a press while the text is on its way does nothing", () => {
  assert.deepEqual(holdEdge({edge: "down", source: "key", state: "transcribing", owner: null}), {action: "none", owner: null})
  assert.deepEqual(holdEdge({edge: "up", source: "key", state: "transcribing", owner: null}), {action: "none", owner: null})
})

test("a release after the dictation ended some other way does nothing", () => {
  // Escape, an error or the longest a dictation may be ended it first.
  assert.deepEqual(holdEdge({edge: "up", source: "key", state: "idle", owner: "key"}), {action: "none", owner: null})
  assert.deepEqual(holdEdge({edge: "up", source: "key", state: "transcribing", owner: "key"}), {action: "none", owner: null})
})

test("the app names its sources from a known list, and others are not acted on", () => {
  assert.equal(appSource("flic"), "app-flic")
  assert.equal(appSource("key"), "app-key")
  assert.equal(appSource("<script>"), null)
  assert.equal(appSource(undefined), null)
})

test("an app's press counts only while push-to-talk is on and no key is being chosen", () => {
  assert.equal(appPress({source: "key", chosen: "VolumeDown", capturing: false}), true)
  assert.equal(appPress({source: "flic", chosen: "VolumeDown", capturing: false}), true)
  assert.equal(appPress({source: "flic", chosen: "F13", capturing: false}), true)
  // The app may send a press of the key it caught before it hears that
  // the choice moved to a key it does not catch, or to none.
  assert.equal(appPress({source: "key", chosen: "F13", capturing: false}), false)
  assert.equal(appPress({source: "key", chosen: null, capturing: false}), false)
  assert.equal(appPress({source: "flic", chosen: null, capturing: false}), false)
  assert.equal(appPress({source: "key", chosen: "VolumeDown", capturing: true}), false)
  assert.equal(appPress({source: "flic", chosen: "VolumeDown", capturing: true}), false)
  assert.equal(appPress({source: "nonsense", chosen: "VolumeDown", capturing: false}), false)
})

test("a key the app names counts only while it is the key chosen", () => {
  // Review of #229, finding 8: a press of Volume down that reached the
  // page after Volume up was chosen started a dictation.
  assert.equal(appPress({source: "key", key: "VolumeDown", chosen: "VolumeDown", capturing: false}), true)
  assert.equal(appPress({source: "key", key: "VolumeDown", chosen: "VolumeUp", capturing: false}), false)
  assert.equal(appPress({source: "key", key: "VolumeUp", chosen: "F13", capturing: false}), false)
  // An app before 0.3.1 names no key.
  assert.equal(appPress({source: "key", chosen: "VolumeUp", capturing: false}), true)
})
