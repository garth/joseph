// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs).

import assert from "node:assert/strict"
import {test} from "node:test"
import {wheelLines} from "../js/wheel.js"

const screen = {lineHeight: 15, rows: 30}

// Feeds a stream of events, 16 ms apart unless one says otherwise, and
// gives back the lines scrolled for each.
function feed(lines, events, metrics = screen) {
  let time = 1000
  return events.map(event => {
    time += event.gap ?? 16
    return lines({deltaY: 0, deltaMode: 0, ctrlKey: false, timeStamp: time, ...event}, metrics)
  })
}

const sum = list => list.reduce((total, n) => total + n, 0)

test("small pixel deltas add up to a line for each line's height", () => {
  const out = feed(wheelLines(), Array(30).fill({deltaY: 4}))
  assert.equal(sum(out), 8)
  assert.deepEqual(out.slice(0, 8), [0, 0, 0, 1, 0, 0, 0, 1])
})

test("the remainder is carried over to the next event", () => {
  assert.deepEqual(feed(wheelLines(), [{deltaY: 20}, {deltaY: 20}, {deltaY: 20}]), [1, 1, 2])
})

test("scrolling up gives negative lines", () => {
  assert.equal(sum(feed(wheelLines(), Array(30).fill({deltaY: -4}))), -8)
})

test("a swipe with inertia scrolls as far as its pixels and no further", () => {
  const events = []
  for (let delta = 40; delta >= 1; delta *= 0.93) events.push({deltaY: delta})
  const pixels = sum(events.map(event => event.deltaY))
  assert.equal(sum(feed(wheelLines(), events)), Math.floor(pixels / screen.lineHeight))
})

test("a notch of a mouse wheel moves a few lines", () => {
  assert.deepEqual(feed(wheelLines(), [{deltaY: 100, gap: 150}, {deltaY: 100, gap: 150}, {deltaY: 100, gap: 150}]), [6, 7, 7])
})

test("a delta in lines is that many lines", () => {
  assert.deepEqual(feed(wheelLines(), [{deltaY: 3, deltaMode: 1}, {deltaY: -3, deltaMode: 1}]), [3, -3])
})

test("a delta in pages is that many screens", () => {
  assert.deepEqual(feed(wheelLines(), [{deltaY: 1, deltaMode: 2}]), [30])
})

test("an event with no vertical movement scrolls nothing", () => {
  assert.equal(sum(feed(wheelLines(), Array(20).fill({deltaY: 0, deltaX: 12}))), 0)
})

test("a pinch scrolls nothing and leaves the remainder alone", () => {
  assert.deepEqual(feed(wheelLines(), [{deltaY: 10}, {deltaY: 50, ctrlKey: true}, {deltaY: 5}]), [0, 0, 1])
})

test("a change of direction drops the remainder", () => {
  assert.deepEqual(feed(wheelLines(), [{deltaY: 14}, {deltaY: -14}, {deltaY: -1}]), [0, 0, -1])
})

test("a pause drops the remainder", () => {
  assert.deepEqual(feed(wheelLines(), [{deltaY: 14}, {deltaY: 14, gap: 1000}, {deltaY: 1}]), [0, 0, 1])
})

test("one event scrolls a page at most", () => {
  assert.deepEqual(feed(wheelLines(), [{deltaY: 3000}]), [30])
})

test("a flick is held to a page at once and five pages a second after it", () => {
  // Two seconds of events that each ask for ten lines: 1200 lines in all.
  const out = feed(wheelLines(), Array(120).fill({deltaY: 150}))
  const total = sum(out)
  assert.ok(total <= 30 + 2 * 5 * 30, `scrolled ${total} lines`)
  assert.ok(total >= 300, `scrolled ${total} lines`)
})

test("what a flick was not allowed is dropped when it ends", () => {
  const lines = wheelLines()
  feed(lines, Array(60).fill({deltaY: 600}))
  assert.deepEqual(feed(lines, [{deltaY: 1, gap: 2000}]), [0])
})

test("nothing is scrolled while the size of a line is unknown", () => {
  assert.deepEqual(feed(wheelLines(), [{deltaY: 100}], {lineHeight: 0, rows: 30}), [0])
  assert.deepEqual(feed(wheelLines(), [{deltaY: 100}], {lineHeight: NaN, rows: 30}), [0])
})
