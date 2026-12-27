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

// The end of speech: the watch tells of a short quiet, and the server's
// answer sets how long that one pause must last.

// Feeds frames of 100 ms at the levels given and answers what the watch
// said and told of, in order: "pause@19" (at the frame of that number),
// "quiet@300" (after that much quiet), "speech". The watch has heard the
// room first, since a first frame that is loud is taken for the room.
const watched = (levels, act = () => {}) => {
  const seen = []
  const watch = pauseWatch({}, {quiet: ms => seen.push(`quiet@${ms}`), speech: () => seen.push("speech")})
  for (const level of quiet(3)) watch.feed(level, 100)
  levels.forEach((level, i) => {
    const said = watch.feed(level, 100)
    if (said) seen.push(`${said}@${i}`)
    act(watch, i, seen)
  })
  return seen
}

test("a quiet of askMs after speech is told of once, and speech after it too", () => {
  const seen = watched([...loud(5), ...quiet(10), ...loud(5), ...quiet(2), ...loud(5), ...quiet(4)])
  assert.deepEqual(seen, ["quiet@300", "speech", "quiet@300"])
})

test("no quiet is told of before there has been speech", () => {
  assert.deepEqual(watched([...quiet(20), ...loud(1), ...quiet(20)]), [])
})

test("a click in the quiet neither ends the pause nor is speech again", () => {
  const seen = watched([...loud(5), ...quiet(5), 0.4, ...quiet(9)])
  assert.deepEqual(seen, ["quiet@300", "pause@19"])
})

test("without an answer the pause is quietMs, as it always was", () => {
  const seen = watched([...loud(5), ...quiet(20)])
  assert.deepEqual(seen, ["quiet@300", "pause@19"])
})

test("a short wait ends the pause sooner", () => {
  const seen = watched([...loud(5), ...quiet(20)], (watch, i) => {
    if (i === 7) assert.equal(watch.setQuiet(600), true)
  })
  assert.deepEqual(seen, ["quiet@300", "pause@10"])
})

test("a long wait keeps the dictation open through a longer pause", () => {
  const seen = watched([...loud(5), ...quiet(25), ...loud(5), ...quiet(40)], (watch, i) => {
    if (i === 7) watch.setQuiet(3000)
  })
  // The second pause is an ordinary one again.
  assert.deepEqual(seen, ["quiet@300", "speech", "quiet@300", "pause@49"])
})

test("a long wait does end the dictation in the end", () => {
  const seen = watched([...loud(5), ...quiet(40)], (watch, i) => {
    if (i === 7) watch.setQuiet(3000)
  })
  assert.deepEqual(seen, ["quiet@300", "pause@34"])
})

test("an answer that comes late ends a pause already long enough at the next frame", () => {
  const seen = watched([...loud(5), ...quiet(20)], (watch, i) => {
    if (i === 14) watch.setQuiet(600)
  })
  assert.deepEqual(seen, ["quiet@300", "pause@15"])
})

test("null puts the usual pause back", () => {
  const seen = watched([...loud(5), ...quiet(20)], (watch, i) => {
    if (i === 7) watch.setQuiet(3000)
    if (i === 8) assert.equal(watch.setQuiet(null), true)
  })
  assert.deepEqual(seen, ["quiet@300", "pause@19"])
})

test("the wait is kept within leastQuietMs and mostQuietMs", () => {
  const short = watched([...loud(5), ...quiet(20)], (watch, i) => {
    if (i === 7) watch.setQuiet(0)
  })
  assert.deepEqual(short, ["quiet@300", `pause@${5 + PAUSE.leastQuietMs / 100 - 1}`])

  const long = watched([...loud(5), ...quiet(80)], (watch, i) => {
    if (i === 7) watch.setQuiet(600_000)
  })
  assert.deepEqual(long, ["quiet@300", `pause@${5 + PAUSE.mostQuietMs / 100 - 1}`])
})

test("an answer with no pause to apply to changes nothing", () => {
  const watch = pauseWatch()
  assert.equal(watch.setQuiet(600), false)
  for (const level of [...quiet(3), ...loud(5)]) watch.feed(level, 100)
  assert.equal(watch.setQuiet(600), false)
  // Speech began again before the answer came: it is for a pause that is over.
  const seen = watched([...loud(5), ...quiet(4), ...loud(5), ...quiet(20)], (w, i) => {
    if (i === 10) assert.equal(w.setQuiet(600), false)
  })
  assert.deepEqual(seen, ["quiet@300", "speech", "quiet@300", "pause@28"])
})

test("an answer that is not a number changes nothing", () => {
  const seen = watched([...loud(5), ...quiet(20)], (watch, i) => {
    if (i === 7) {
      assert.equal(watch.setQuiet("600"), false)
      assert.equal(watch.setQuiet(NaN), false)
      assert.equal(watch.setQuiet({}), false)
    }
  })
  assert.deepEqual(seen, ["quiet@300", "pause@19"])
})

test("after the dictation has ended an answer changes nothing", () => {
  const watch = pauseWatch()
  const said = [...quiet(3), ...loud(5), ...quiet(15)].map(level => watch.feed(level, 100))
  assert.equal(said.at(-1), "pause")
  assert.equal(watch.setQuiet(3000), false)
})

test("heard() gives the quiet so far", () => {
  const watch = pauseWatch()
  for (const level of [...quiet(3), ...loud(5), ...quiet(4)]) watch.feed(level, 100)
  assert.equal(watch.heard().quietMs, 400)
})

test("the longest dictation still ends at longestMs, whatever the wait", () => {
  const levels = []
  while (levels.length < PAUSE.longestMs / 100 + 20) levels.push(...loud(10), ...quiet(4))
  const seen = watched(levels, watch => watch.setQuiet(5000))
  // The three frames of the room count towards it.
  assert.equal(seen.at(-1), `limit@${PAUSE.longestMs / 100 - 1 - 3}`)
})
