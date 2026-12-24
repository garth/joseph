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
  const watch = pauseWatch({quietMs: 200, speechMs: 100, runMs: 100})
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

test("talk nearby that never stops ends the dictation at longestMs", () => {
  const levels = []
  while (levels.length < PAUSE.longestMs / 100 + 20) levels.push(...loud(4), ...quiet(1))
  const said = run(levels)
  assert.equal(said.indexOf("limit"), PAUSE.longestMs / 100 - 1)
  assert.equal(said.filter(Boolean).length, 1)
})

test("a steady hum, however loud, is the room's and not speech", () => {
  const said = run(loud(PAUSE.longestMs / 100 + 20))
  assert.equal(said.indexOf("nothing"), PAUSE.waitMs / 100 - 1)
})

test("speech broken by short gaps ends at longestMs too", () => {
  const levels = []
  while (levels.length < PAUSE.longestMs / 100 + 20) levels.push(...loud(8), ...quiet(5))
  assert.ok(run(levels).includes("limit"))
})

// What the Pixel test of #223 found: a dictation in a quiet room ran 14.2 s
// before a pause ended it, and once a quiet room alone gave words.

const level = (n, value) => Array(n).fill(value)
const repeat = (times, ...parts) => Array.from({length: times}, () => parts.flat()).flat()

test("single frames of noise after speech do not hold the pause off", () => {
  const said = run([...level(5, 0.02), ...level(10, 0.6), ...repeat(20, level(4, 0.02), level(1, 0.2))])
  const at = said.indexOf("pause")
  assert.ok(at > 0, "it ends on a pause")
  // About quietMs after the last word, not when the noise stops.
  assert.ok(at - 15 <= PAUSE.quietMs / 100 + 1, `it took ${(at - 14) * 100} ms`)
})

test("scattered frames of noise never add up to speech", () => {
  const said = run(repeat(6, level(19, 0.02), level(1, 0.2)))
  assert.ok(!said.includes("pause"))
  assert.equal(said.indexOf("nothing"), PAUSE.waitMs / 100 - 1)
})

test("steady noise louder than the fixed level is the room's, not speech", () => {
  const said = run([...level(10, 0.15), ...level(10, 0.7), ...level(40, 0.15)])
  assert.equal(said.indexOf("pause"), 20 + PAUSE.quietMs / 100 - 1)
})

test("noise rising after speech, as the phone's gain comes up, is not speech", () => {
  const rising = Array.from({length: 30}, (_, i) => 0.02 + i * 0.01)
  const said = run([...level(5, 0.02), ...level(10, 0.8), ...rising])
  assert.equal(said.indexOf("pause"), 15 + PAUSE.quietMs / 100 - 1)
})

test("speech begun before the room was heard still counts once a gap shows the room", () => {
  const said = run([...level(4, 0.6), 0.02, ...level(6, 0.6), ...level(20, 0.02)])
  assert.equal(said.indexOf("pause"), 11 + PAUSE.quietMs / 100 - 1)
})

test("it says how much clear speech it heard", () => {
  const loudly = pauseWatch()
  for (const value of [...level(5, 0.02), ...level(10, 0.6), ...level(5, 0.02)]) loudly.feed(value, 100)
  assert.equal(loudly.heard().faint, false)
  assert.equal(loudly.heard().speechMs, 1000)

  // Speech above the room but faint: Whisper's words from it may be its own.
  const faintly = pauseWatch()
  for (const value of [...level(5, 0.02), ...level(10, 0.15), ...level(5, 0.02)]) faintly.feed(value, 100)
  assert.equal(faintly.heard().speechMs, 1000)
  assert.equal(faintly.heard().faint, true)

  assert.equal(pauseWatch().heard().faint, true)
})
