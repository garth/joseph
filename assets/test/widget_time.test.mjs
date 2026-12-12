// Tests for assets/js/widget_time.js.
//
// Run with: node --test assets/test/
// `mix test` runs them too when node is installed
// (test/joseph_web/assets_test.exs).
import {test} from "node:test"
import assert from "node:assert/strict"
import {whenText} from "../js/widget_time.js"

const duration = s => (s < 60 ? `${s} s` : `${Math.floor(s / 60)} min`)

test("a relative time says in or ago", () => {
  assert.equal(whenText(600, "relative", duration), "in 10 min")
  assert.equal(whenText(-600, "relative", duration), "10 min ago")
  assert.equal(whenText(0, "relative", duration), "in 0 s")
})

test("a countdown says how long is left, and Reached after", () => {
  assert.equal(whenText(600, "countdown", duration), "10 min to go")
  assert.equal(whenText(0, "countdown", duration), "Reached")
  assert.equal(whenText(-5, "countdown", duration), "Reached")
})
