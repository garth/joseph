// Which tab reads a reply (assets/js/one_tab.js). Two real tabs are in
// read_aloud_dom.test.mjs.
import {test} from "node:test"
import assert from "node:assert/strict"
import {claim, KEPT, nameOf, patience} from "../js/one_tab.js"

// Locks as the browser gives them, for `ifAvailable`.
function lockManager() {
  const held = new Set()
  return {
    held,
    request(name, options, callback) {
      assert.deepEqual(options, {ifAvailable: true})
      if (held.has(name)) return Promise.resolve(callback(null))
      held.add(name)
      return Promise.resolve(callback({name})).then(() => held.delete(name))
    },
  }
}

test("a reply is given to one tab, and stays its own", async () => {
  const locks = lockManager()
  assert.equal(await claim("a", locks), true)
  assert.equal(await claim("a", locks), false)
  assert.equal(await claim("b", locks), true)
  for (let i = 0; i < KEPT + 5; i++) await claim(`later-${i}`, locks)
  await new Promise(resolve => setTimeout(resolve))
  assert.equal(locks.held.size, KEPT, "the oldest are let go")
})

test("where the browser refuses the locks, the tab reads", async () => {
  const locks = {request: () => Promise.reject(new Error("SecurityError"))}
  assert.equal(await claim("a", locks), true)
})

test("a tab that is reading comes first, then one in sight", () => {
  assert.equal(patience(true, true), 0)
  assert.ok(patience(false, false) < patience(false, true))
})

test("a reply's name has its number and its words", () => {
  assert.equal(nameOf(5, ["Hello.", "You."]), nameOf(5, ["Hello.", "You."]))
  assert.notEqual(nameOf(5, ["Hello."]), nameOf(6, ["Hello."]))
  assert.notEqual(nameOf(5, ["Hello."]), nameOf(5, ["Goodbye."]))
})
