// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs). The focus itself is
// tested in a browser, in task_motion_dom.test.mjs.

import assert from "node:assert/strict"
import {test} from "node:test"
import {heirs} from "../js/keep_focus.js"

test("the rows after the one that left come first, then those before it", () => {
  assert.deepEqual(heirs("c", ["a", "b", "c", "d", "e"], ["a", "b", "d", "e"]), ["d", "e", "b", "a"])
})

test("the last row gives way to the one before it", () => {
  assert.deepEqual(heirs("c", ["a", "b", "c"], ["a", "b"]), ["b", "a"])
})

test("a row that only changed its place keeps the focus", () => {
  assert.deepEqual(heirs("c", ["a", "later", "c"], ["a", "c", "later"]), ["c", "later", "a"])
})

test("neighbours that left with it are passed over", () => {
  assert.deepEqual(heirs("b", ["a", "b", "c", "d"], ["d"]), ["d"])
  assert.deepEqual(heirs("a", ["heading", "a"], []), [])
})
