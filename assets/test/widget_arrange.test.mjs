// Tests for assets/js/widget_arrange.js.
//
// Run with: node --test assets/test/
// `mix test` runs them too when node is installed
// (test/joseph_web/assets_test.exs).
import {test} from "node:test"
import assert from "node:assert/strict"
import {dropIndex, moves, withAsk} from "../js/widget_arrange.js"

const order = ["a", "b", "c", "d"]

test("a card dropped before or after another lands beside it", () => {
  assert.equal(dropIndex(order, "a", "c", false), 1)
  assert.equal(dropIndex(order, "a", "c", true), 2)
  assert.equal(dropIndex(order, "d", "a", false), 0)
  assert.equal(dropIndex(order, "b", "d", true), 3)
})

test("a card dropped on itself or nowhere stays where it is", () => {
  assert.equal(dropIndex(order, "b", "b", true), 1)
  assert.equal(dropIndex(order, "b", "zzz", false), 1)
  assert.equal(dropIndex(order, "zzz", "a", false), null)
})

test("only a drop to a new place is a move", () => {
  assert.equal(moves(order, "b", 1), false)
  assert.equal(moves(order, "b", dropIndex(order, "b", "a", true)), false)
  assert.equal(moves(order, "b", dropIndex(order, "b", "c", true)), true)
  assert.equal(moves(order, "zzz", null), false)
})

test("the line about a widget goes in an empty box, or after a draft", () => {
  const line = "About the widget `fitness` (Fitness): "
  assert.equal(withAsk("", line), line)
  assert.equal(withAsk("   \n", line), line)
  assert.equal(withAsk(null, line), line)
  assert.equal(withAsk("Half a thought  \n", line), `Half a thought\n\n${line}`)
})
