import {test} from "node:test"
import assert from "node:assert/strict"
import {panelText} from "../js/dictation_panel.js"

test("a tap-started dictation says to tap to stop, with the tip about holding until it has been used", () => {
  assert.deepEqual(panelText({state: "listening", mode: "tap", heldBefore: false}), {
    hint: "Tap to stop",
    tip: "Or hold the microphone while you speak, and let go to stop",
    stop: true,
  })
  assert.equal(panelText({state: "listening", mode: "tap", heldBefore: true}).tip, "")
})

test("a press not yet long enough to be a hold reads as a tap", () => {
  assert.equal(panelText({state: "listening", mode: "pressed", heldBefore: true}).hint, "Tap to stop")
})

test("a held dictation says to let go, and the panel is not a stop button under the finger", () => {
  assert.deepEqual(panelText({state: "listening", mode: "hold", heldBefore: false}), {
    hint: "Release to stop",
    tip: "",
    stop: false,
  })
})

test("transcribing cannot be stopped from the panel, and idle shows no panel", () => {
  assert.equal(panelText({state: "transcribing", mode: "tap"}).stop, false)
  assert.equal(panelText({state: "idle", mode: "tap"}), null)
  assert.equal(panelText({state: "error", mode: "tap"}), null)
})

test("a dictation the assistant gesture started says a pause or a tap ends it", () => {
  assert.deepEqual(panelText({state: "listening", mode: "assist", heldBefore: false}), {
    hint: "Listening",
    tip: "Pause when you have finished, or tap to stop",
    stop: true,
  })
  assert.equal(panelText({state: "starting", mode: "assist", heldBefore: false}).stop, true)
})

test("a recording with no connection says that it is kept, and makes way for the page's message once it has stopped", () => {
  const tip = "No connection: what you say is kept and sent when it is back"
  assert.deepEqual(panelText({state: "listening", mode: "tap", heldBefore: false, waiting: true}), {
    hint: "Tap to stop",
    tip,
    stop: true,
  })
  assert.deepEqual(panelText({state: "listening", mode: "hold", waiting: true}), {hint: "Release to stop", tip, stop: false})
  assert.equal(panelText({state: "listening", mode: "assist", waiting: true}).tip, tip)
  // The message under it has the buttons to try again or discard.
  assert.equal(panelText({state: "transcribing", mode: "tap", waiting: true}), null)
})
