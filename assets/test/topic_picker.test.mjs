import {test} from "node:test"
import assert from "node:assert/strict"
import {placement, target} from "../js/topic_picker.js"

test("hangs under the header bar with its left edge at the button's", () => {
  const place = placement({
    button: {bottom: 52, left: 120},
    bar: {bottom: 64},
    width: 1440,
    panelWidth: 288,
    gutter: 16,
  })
  assert.deepEqual(place, {top: 72, left: 120})
})

test("stays inside the window on both sides", () => {
  assert.equal(
    placement({button: {bottom: 52, left: 4}, width: 400, panelWidth: 288, gutter: 16}).left,
    16,
  )
  assert.equal(
    placement({button: {bottom: 52, left: 300}, width: 400, panelWidth: 288, gutter: 16}).left,
    96,
  )
})

const labels = ["All topics", "Calendar", "Topic filter", "Tasks"]

test("arrows, Home and End move between the options and stop at the ends", () => {
  assert.equal(target("ArrowDown", -1, labels), 0)
  assert.equal(target("ArrowDown", 1, labels), 2)
  assert.equal(target("ArrowDown", 3, labels), 3)
  assert.equal(target("ArrowUp", 0, labels), 0)
  assert.equal(target("ArrowUp", 2, labels), 1)
  assert.equal(target("Home", 2, labels), 0)
  assert.equal(target("End", 0, labels), 3)
})

test("a letter goes to the next option that begins with it, round to the first", () => {
  assert.equal(target("t", 0, labels), 2)
  assert.equal(target("t", 2, labels), 3)
  assert.equal(target("T", 3, labels), 2)
  assert.equal(target("c", 3, labels), 1)
  assert.equal(target("z", 0, labels), null)
})

test("other keys and an empty list move nowhere", () => {
  assert.equal(target("Tab", 0, labels), null)
  assert.equal(target(" ", 0, labels), null)
  assert.equal(target("ArrowDown", -1, []), null)
})
