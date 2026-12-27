// The moment the Android app shows a page out of sight for (stir.js).
import assert from "node:assert/strict"
import {test} from "node:test"
import {STIR_MS, ignoreStirs} from "../js/stir.js"

// A window that is its own document: only the order of the listeners matters.
function opened(t) {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const win = new EventTarget()
  Object.assign(win, {
    document: win,
    visibilityState: "hidden",
    Event,
    setTimeout: (...args) => setTimeout(...args),
    clearTimeout: timer => clearTimeout(timer),
  })
  let stir
  ignoreStirs((type, callback) => {
    assert.equal(type, "stir")
    stir = callback
  }, win)
  const heard = []
  win.addEventListener("visibilitychange", () => heard.push(win.visibilityState))
  const turn = state => {
    win.visibilityState = state
    win.dispatchEvent(new Event("visibilitychange"))
  }
  return {stir: () => stir(), heard, turn, tick: ms => t.mock.timers.tick(ms)}
}

test("the page does not hear of being shown for a moment", t => {
  const {stir, heard, turn, tick} = opened(t)
  stir()
  turn("visible")
  turn("hidden")
  tick(STIR_MS)
  assert.deepEqual(heard, [])
  turn("visible")
  assert.deepEqual(heard, ["visible"])
})

test("a user who came back meanwhile is heard of when it is over", t => {
  const {stir, heard, turn, tick} = opened(t)
  stir()
  turn("visible")
  tick(STIR_MS - 1)
  assert.deepEqual(heard, [])
  tick(1)
  assert.deepEqual(heard, ["visible"])
})
