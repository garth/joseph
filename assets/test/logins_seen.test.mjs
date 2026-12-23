// Tests for assets/js/logins_seen.js with a fake hook and document.
//
// Run with: node --test assets/test/
import {test} from "node:test"
import assert from "node:assert/strict"
import {loginsSeen} from "../js/logins_seen.js"

function setup(visibilityState) {
  const pushed = []
  const handlers = {}
  const hook = {
    pushEvent: (name, payload) => pushed.push([name, payload]),
    handleEvent: (name, fn) => { handlers[name] = fn },
  }
  const doc = {visibilityState}
  const check = loginsSeen(hook, doc)
  return {pushed, doc, check, shown: ids => handlers.logins_shown({ids})}
}

test("a page on screen says at once that it showed the logins", () => {
  const {pushed, shown} = setup("visible")
  shown(["a", "b"])
  assert.deepEqual(pushed, [["logins_seen", {ids: ["a", "b"]}]])
})

test("a page in the background says nothing until it comes on screen, and then once", () => {
  const {pushed, doc, check, shown} = setup("hidden")
  shown(["a"])
  check()
  assert.deepEqual(pushed, [])

  doc.visibilityState = "visible"
  check()
  check()
  assert.deepEqual(pushed, [["logins_seen", {ids: ["a"]}]])
})

test("only the latest notice's logins go back, since it holds the earlier ones", () => {
  const {pushed, doc, check, shown} = setup("hidden")
  shown(["a"])
  shown(["a", "b"])
  doc.visibilityState = "visible"
  check()
  assert.deepEqual(pushed, [["logins_seen", {ids: ["a", "b"]}]])
})

test("nothing goes back when nothing was shown", () => {
  const {pushed, check} = setup("visible")
  check()
  assert.deepEqual(pushed, [])
})
