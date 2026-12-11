import {test} from "node:test"
import assert from "node:assert/strict"
import {pressEnd} from "../js/press.js"

const hold = {held: true, state: "listening", mode: "hold", startedByPress: true}

test("letting go of a hold stops the dictation", () => {
  assert.deepEqual(pressEnd({...hold, kind: "up"}), {action: "stop", mode: "hold", waitForLift: false})
})

test("a cancelled pointer during a hold is not a release: the recording goes on until the finger lifts", () => {
  // As Chrome on Android seemed to, a few seconds into a hold.
  const cancelled = pressEnd({...hold, kind: "cancel"})
  assert.deepEqual(cancelled, {action: "keep", mode: "tap", waitForLift: true})

  // The touch still ends when the finger leaves the screen, and that stops.
  assert.deepEqual(pressEnd({...hold, mode: cancelled.mode, kind: "lift"}), {
    action: "stop",
    mode: "hold",
    waitForLift: false,
  })
})

test("a cancel while the microphone is still opening keeps the press going too", () => {
  const starting = {...hold, state: "starting", mode: "pressed"}
  assert.equal(pressEnd({...starting, kind: "cancel"}).action, "keep")
  assert.equal(pressEnd({...starting, mode: "tap", kind: "lift"}).action, "stopWhenListening")
})

test("a short press is a tap, and lifting does not stop", () => {
  const press = {held: false, state: "listening", mode: "pressed", startedByPress: true}
  assert.deepEqual(pressEnd({...press, kind: "up"}), {action: "none", mode: "tap", waitForLift: false})
  // Cancelled and lifted before it was a hold: a tap as well.
  assert.deepEqual(pressEnd({...press, mode: "tap", kind: "lift"}), {action: "none", mode: "tap", waitForLift: false})
})

test("letting go before the microphone opens stops it once it has", () => {
  assert.equal(pressEnd({...hold, state: "starting", kind: "up"}).action, "stopWhenListening")
})

test("a press that did not start the dictation, or one that is no longer recording, does nothing", () => {
  assert.equal(pressEnd({...hold, startedByPress: false, kind: "up"}).action, "none")
  assert.equal(pressEnd({...hold, startedByPress: false, kind: "cancel"}).action, "none")
  assert.equal(pressEnd({...hold, state: "transcribing", kind: "cancel"}).action, "none")
  assert.equal(pressEnd({...hold, state: "idle", kind: "lift"}).action, "none")
})
