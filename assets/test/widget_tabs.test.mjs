// Tests for the pure parts of assets/js/widget_tabs.js.
//
// Run with: node --test assets/test/
// `mix test` runs them too when node is installed
// (test/joseph_web/assets_test.exs).
import {test} from "node:test"
import assert from "node:assert/strict"
import {chosenIndex, keyTarget} from "../js/widget_tabs.js"

const labels = ["Today", "Last 7 days", "Month"]

test("the tab chosen on this device is found by its label", () => {
  assert.equal(chosenIndex(labels, "Last 7 days", "0"), 1)
  assert.equal(chosenIndex(labels, "Month", "1"), 2)
})

test("without a choice, or one whose tab has gone, the default shows", () => {
  assert.equal(chosenIndex(labels, null, "1"), 1)
  assert.equal(chosenIndex(labels, "Year", "2"), 2)
  assert.equal(chosenIndex(labels, "", "0"), 0)
})

test("a default that is not one of the tabs falls back to the first", () => {
  assert.equal(chosenIndex(labels, null, "3"), 0)
  assert.equal(chosenIndex(labels, null, "-1"), 0)
  assert.equal(chosenIndex(labels, null, undefined), 0)
  assert.equal(chosenIndex(labels, null, "x"), 0)
})

test("Left and Right move to the next tab and wrap round", () => {
  assert.equal(keyTarget("ArrowRight", 0, 3), 1)
  assert.equal(keyTarget("ArrowRight", 2, 3), 0)
  assert.equal(keyTarget("ArrowLeft", 1, 3), 0)
  assert.equal(keyTarget("ArrowLeft", 0, 3), 2)
})

test("Home and End go to the first and last tab, and other keys do nothing", () => {
  assert.equal(keyTarget("Home", 2, 3), 0)
  assert.equal(keyTarget("End", 0, 3), 2)
  assert.equal(keyTarget("ArrowDown", 0, 3), null)
  assert.equal(keyTarget("Enter", 0, 3), null)
  assert.equal(keyTarget("a", 0, 3), null)
})
