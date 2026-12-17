// Tests for the pure parts of assets/js/ptt.js: which key is in use, what
// each key event does, and what a press or a release does to a dictation.
//
// Run with: node --test assets/test/
import {test} from "node:test"
import assert from "node:assert/strict"
import {APP_KEYS, DEFAULT_KEY, KEYS, appCatchesKeys, appSource, chosenKey, holdEdge, keyEvent, usableKey} from "../js/ptt.js"

test("with nothing stored the default key, F13, is in use", () => {
  assert.equal(DEFAULT_KEY, "F13")
  assert.equal(chosenKey(null), "F13")
  assert.equal(chosenKey(undefined), "F13")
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
  assert.equal(appCatchesKeys("Mozilla/5.0 (X11; Linux x86_64) Chrome/140"), false)
  assert.equal(appCatchesKeys(agent("0.1.0")), false)
  assert.equal(appCatchesKeys(agent("0.2.0")), false)
  assert.equal(appCatchesKeys(agent("0.2.9")), false)
  assert.equal(appCatchesKeys(agent("0.3.0")), true)
  assert.equal(appCatchesKeys(agent("0.10.0")), true)
  assert.equal(appCatchesKeys(agent("1.0.0")), true)
  assert.equal(appCatchesKeys(agent("junk")), false)
})

const key = {key: "F13", chosen: "F13"}

test("the first keydown presses and the keyup releases", () => {
  assert.deepEqual(keyEvent({...key, type: "keydown", down: false}), {action: "press", down: true})
  assert.deepEqual(keyEvent({...key, type: "keyup", down: true}), {action: "release", down: false})
})

test("the keyboard's repeats are swallowed and change nothing", () => {
  assert.deepEqual(keyEvent({...key, type: "keydown", repeat: true, down: true}), {action: "swallow", down: true})
  // A second keydown with no repeat flag (some keyboards) is a repeat too.
  assert.deepEqual(keyEvent({...key, type: "keydown", down: true}), {action: "swallow", down: true})
  // A repeat after the page lost the key does not press it again.
  assert.deepEqual(keyEvent({...key, type: "keydown", repeat: true, down: false}), {action: "swallow", down: true})
})

test("a keyup with no keydown before it is swallowed, not a release", () => {
  assert.deepEqual(keyEvent({...key, type: "keyup", down: false}), {action: "swallow", down: false})
})

test("other keys, and every key while push-to-talk is off, pass", () => {
  assert.deepEqual(keyEvent({type: "keydown", key: "Enter", chosen: "F13", down: false}), {action: "pass", down: false})
  assert.deepEqual(keyEvent({type: "keydown", key: "a", chosen: "F13", down: true}), {action: "pass", down: true})
  assert.deepEqual(keyEvent({type: "keydown", key: "F13", chosen: null, down: false}), {action: "pass", down: false})
})

test("losing the window or the page while the key is held is a release", () => {
  assert.deepEqual(keyEvent({type: "blur", down: true}), {action: "release", down: false})
  assert.deepEqual(keyEvent({type: "blur", down: false}), {action: "pass", down: false})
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

test("the app names its sources from a known list", () => {
  assert.equal(appSource("flic"), "app-flic")
  assert.equal(appSource("key"), "app-key")
  assert.equal(appSource("<script>"), "app-other")
  assert.equal(appSource(undefined), "app-other")
})
