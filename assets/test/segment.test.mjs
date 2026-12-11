// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs).

import assert from "node:assert/strict"
import {test} from "node:test"
import {follow, intact, replace, undo, retyped} from "../js/segment.js"

const seg = {start: 6, text: "Ask Joseph now"}
const value = "Note: Ask Joseph now. Thanks"

test("an edit before the segment moves it, and one behind it leaves it", () => {
  assert.deepEqual(follow(seg, value, "Hi. " + value), {start: 10, text: "Ask Joseph now"})
  assert.deepEqual(follow(seg, value, value.replace("Note: ", "")), {start: 0, text: "Ask Joseph now"})
  assert.deepEqual(follow(seg, value, value + " a lot"), seg)
  assert.deepEqual(follow(seg, value, value.replace(". Thanks", "")), seg)
})

test("typing at an edge belongs to the segment unless a space keeps it apart", () => {
  assert.deepEqual(follow(seg, value, value.replace("now", "now please")), seg, "a space before it")
  assert.deepEqual(follow(seg, value, value.replace("now.", "nowt.")), {start: 6, text: "Ask Joseph nowt"})
  assert.deepEqual(follow({start: 0, text: "Ask"}, "Ask", "Ask "), {start: 0, text: "Ask"})
  assert.deepEqual(follow({start: 2, text: "Ask"}, "a Ask", "a, Ask"), {start: 3, text: "Ask"})
})

test("an edit inside it changes its text, and one across an edge loses it", () => {
  assert.deepEqual(follow(seg, value, value.replace("Joseph", "Joe")), {start: 6, text: "Ask Joe now"})
  assert.equal(follow(seg, value, "Hello"), null)
  assert.equal(follow(seg, value, value.replace("Note: Ask", "Please")), null)
  assert.equal(follow(null, value, value), null)
})

test("a correction is put back where it is, and later ones move with it", () => {
  const text = "add Glühwein and Domino's now"
  const segment = {start: 5, text}
  const box = "Note:" + text + "!"
  const changes = [{from: "Blue Queen", to: "Glühwein", at: 4}, {from: "dominoes", to: "Domino's", at: 17}]
  assert.ok(intact(segment, box))

  const first = undo(box, segment, changes, 0)
  assert.equal(first.value, "Note:add Blue Queen and Domino's now!")
  assert.deepEqual(first.changes[1], {from: "dominoes", to: "Domino's", at: 19})
  assert.equal(first.changes[0].undone, true)

  const second = undo(first.value, first.segment, first.changes, 1)
  assert.equal(second.value, "Note:add Blue Queen and dominoes now!")
  assert.equal(undo(second.value, second.segment, second.changes, 1), null, "only once")
  assert.equal(undo("changed", segment, changes, 0), null, "not when the box has changed")
})

test("replace swaps the segment's words", () => {
  assert.deepEqual(replace("Note: raw text!", {start: 6, text: "raw text"}, "new words"), {
    value: "Note: new words!",
    segment: {start: 6, text: "new words"},
  })
})

test("a retyped run of up to four words is what was misheard", () => {
  assert.deepEqual(retyped("Also add Blue Queen to the list.", "Also add Glühwein to the list."), {heard: "Blue Queen", meant: "Glühwein"})
  assert.deepEqual(retyped("check my cowl agenda", "check my khal agenda"), {heard: "cowl", meant: "khal"})
  assert.deepEqual(retyped("add Glühwei.", "add Glühwein."), {heard: "Glühwei", meant: "Glühwein"})
  assert.equal(retyped("same words", "same words"), null)
  assert.equal(retyped("one two three four five", "uno two three four cinco"), null, "two places too far apart")
  assert.equal(retyped("a b c d e f", "x y z w v u"), null, "too long")
  assert.equal(retyped("Use it", "use it"), null, "capitals only")
  assert.equal(retyped("Ask Joseph", "Ask Joseph please"), null, "added, not changed")
})
