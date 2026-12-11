import {test} from "node:test"
import assert from "node:assert/strict"
import {placement} from "../js/usage_panel.js"

test("hangs under the header bar with its right edge at the button's", () => {
  const place = placement({
    button: {bottom: 52, right: 1300},
    bar: {bottom: 64},
    width: 1440,
    gutter: 16,
  })
  assert.deepEqual(place, {top: 72, right: 140})
})

test("never comes closer to the window's edge than the gutter", () => {
  const place = placement({button: {bottom: 52, right: 1436}, bar: null, width: 1440, gutter: 16})
  assert.deepEqual(place, {top: 60, right: 16})
})
