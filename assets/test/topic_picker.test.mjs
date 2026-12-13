import {test} from "node:test"
import assert from "node:assert/strict"
import {placement, target} from "../js/topic_picker.js"

const margins = {left: 8, right: 8, bottom: 16}

test("hangs under the toolbar with its left edge at the button's", () => {
  const place = placement({
    button: {bottom: 52, left: 120},
    bar: {bottom: 64},
    view: {width: 1440, bottom: 1000},
    panelWidth: 320,
    margins,
  })
  assert.deepEqual(place, {top: 70, left: 120, maxHeight: 448})
})

test("hangs under the button itself with no toolbar", () => {
  const place = placement({
    button: {bottom: 52, left: 120},
    view: {width: 1440, bottom: 1000},
    panelWidth: 320,
    margins,
  })
  assert.equal(place.top, 58)
})

test("stays inside the window on both sides, as on a phone", () => {
  const at = left =>
    placement({button: {bottom: 52, left}, view: {width: 320, bottom: 640}, panelWidth: 304, margins}).left
  assert.equal(at(4), 8)
  assert.equal(at(16), 8)
  const wider = left =>
    placement({button: {bottom: 52, left}, view: {width: 390, bottom: 844}, panelWidth: 320, margins}).left
  assert.equal(wider(24), 24)
  assert.equal(wider(200), 62)
})

test("keeps clear of the bottom of the visible window", () => {
  // A phone on its side: little height, so the options scroll inside.
  const place = placement({
    button: {bottom: 110, left: 60},
    bar: {bottom: 118},
    view: {width: 844, bottom: 390},
    panelWidth: 320,
    margins: {left: 47, right: 47, bottom: 29},
  })
  assert.deepEqual(place, {top: 124, left: 60, maxHeight: 237})
  // Never so short that no option shows.
  assert.equal(
    placement({button: {bottom: 300, left: 10}, view: {width: 400, bottom: 320}, panelWidth: 300, margins}).maxHeight,
    132,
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
