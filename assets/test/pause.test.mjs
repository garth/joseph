import {test} from "node:test"
import assert from "node:assert/strict"
import {pauseWatch, PAUSE} from "../js/pause.js"

// Feeds `frames` of 100 ms each at the levels given, and answers what the
// watch said for each.
const run = (levels, options) => {
  const watch = pauseWatch(options)
  return levels.map(level => watch.feed(level, 100))
}
const quiet = n => Array(n).fill(0.01)
const loud = n => Array(n).fill(0.4)

test("speech and then a pause of quietMs ends the dictation", () => {
  const said = run([...quiet(5), ...loud(10), ...quiet(15)])
  assert.equal(said.indexOf("pause"), 5 + 10 + 14)
  assert.equal(said.filter(Boolean).length, 1)
})

test("a short gap between words is not a pause", () => {
  const said = run([...loud(5), ...quiet(10), ...loud(5), ...quiet(5)])
  assert.deepEqual(said.filter(Boolean), [])
})

test("a click shorter than speechMs does not count as speech", () => {
  const said = run([...quiet(5), ...loud(2), ...quiet(30)])
  assert.ok(!said.includes("pause"))
})

test("nothing said by waitMs gives up", () => {
  const said = run(quiet(PAUSE.waitMs / 100 + 5))
  assert.equal(said.indexOf("nothing"), PAUSE.waitMs / 100 - 1)
})

test("once speech has been heard the wait for it no longer runs out", () => {
  const said = run([...quiet(70), ...loud(5), ...quiet(3), ...loud(20), ...quiet(5)])
  assert.deepEqual(said.filter(Boolean), [])
})

test("it says nothing more once it has spoken", () => {
  const watch = pauseWatch({quietMs: 200, speechMs: 100})
  watch.feed(0.5, 100)
  watch.feed(0, 100)
  assert.equal(watch.feed(0, 100), "pause")
  assert.equal(watch.feed(0, 100), null)
  assert.equal(watch.feed(0.9, 100), null)
})

test("frames of any length are counted by their length", () => {
  const watch = pauseWatch()
  assert.equal(watch.feed(0.5, 400), null)
  assert.equal(watch.feed(0.0, 1499), null)
  assert.equal(watch.feed(0.0, 1), "pause")
})

test("noise that never stops ends the dictation at longestMs", () => {
  const said = run(loud(PAUSE.longestMs / 100 + 20))
  assert.equal(said.indexOf("limit"), PAUSE.longestMs / 100 - 1)
  assert.equal(said.filter(Boolean).length, 1)
})

test("speech broken by short gaps ends at longestMs too", () => {
  const levels = []
  while (levels.length < PAUSE.longestMs / 100 + 20) levels.push(...loud(8), ...quiet(5))
  assert.ok(run(levels).includes("limit"))
})
