import {test} from "node:test"
import assert from "node:assert/strict"
import {createHold, micHeld, usable, HOLD_MS} from "../js/mic_hold.js"

function track(over = {}) {
  const listeners = {}
  return {
    readyState: "live",
    muted: false,
    enabled: true,
    stopped: false,
    stop() {
      this.stopped = true
      this.readyState = "ended"
    },
    addEventListener(name, fun) {
      listeners[name] = fun
    },
    fire(name) {
      listeners[name] && listeners[name]()
    },
    ...over,
  }
}

const streamOf = (...tracks) => ({getAudioTracks: () => tracks, getTracks: () => tracks})

function timers() {
  const pending = []
  return {
    setTimer: (fun, ms) => (pending.push({fun, ms}), pending.length),
    clearTimer: id => id && (pending[id - 1] = null),
    pending,
    fire: () => pending.forEach(p => p && p.fun()),
  }
}

test("a kept stream is switched off, then switched on and given back", () => {
  const t = timers()
  const hold = createHold({setTimer: t.setTimer, clearTimer: t.clearTimer})
  const a = track()
  const stream = streamOf(a)
  hold.keep(stream)
  assert.equal(a.enabled, false)
  assert.equal(a.stopped, false)
  assert.equal(hold.holding(), true)
  assert.equal(hold.take(), stream)
  assert.equal(a.enabled, true)
  assert.equal(hold.holding(), false)
  assert.equal(hold.take(), null)
})

test("an unused stream is stopped after the hold time", () => {
  const t = timers()
  const hold = createHold({ms: 1234, setTimer: t.setTimer, clearTimer: t.clearTimer})
  const a = track()
  hold.keep(streamOf(a))
  assert.equal(t.pending[0].ms, 1234)
  t.fire()
  assert.equal(a.stopped, true)
  assert.equal(hold.holding(), false)
})

test("the hold is longer than the minute after which WebKit asks again", () => {
  assert.ok(HOLD_MS > 60_000)
})

test("a stream the system muted or ended is stopped, not given back", () => {
  const hold = createHold()
  const muted = track({muted: true})
  hold.keep(streamOf(muted))
  assert.equal(muted.stopped, true)
  assert.equal(hold.holding(), false)

  const later = track()
  hold.keep(streamOf(later))
  later.muted = true
  assert.equal(hold.take(), null)
  assert.equal(later.stopped, true)
  hold.drop()
})

test("a track that ends while held empties the hold", () => {
  const hold = createHold()
  const a = track()
  hold.keep(streamOf(a))
  a.readyState = "ended"
  a.fire("ended")
  assert.equal(hold.holding(), false)
})

test("dropping stops the held stream, and a newer stream replaces an older one", () => {
  const hold = createHold()
  const a = track()
  const b = track()
  hold.keep(streamOf(a))
  hold.keep(streamOf(b))
  assert.equal(a.stopped, true)
  assert.equal(hold.holding(), true)
  hold.drop()
  assert.equal(b.stopped, true)
  assert.equal(hold.holding(), false)
})

test("usable needs live audio tracks", () => {
  assert.equal(usable(null), false)
  assert.equal(usable(streamOf()), false)
  assert.equal(usable(streamOf(track())), true)
})

test("a stream is stopped at once where none is to be held", () => {
  const t = timers()
  const hold = createHold({ms: 0, setTimer: t.setTimer, clearTimer: t.clearTimer})
  const a = track()
  hold.keep(streamOf(a))
  assert.equal(a.stopped, true)
  assert.equal(hold.holding(), false)
  assert.equal(micHeld(), false)
  assert.equal(hold.take(), null)
  assert.equal(t.pending.length, 0)
})
