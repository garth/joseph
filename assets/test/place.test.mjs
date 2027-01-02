import {test} from "node:test"
import assert from "node:assert/strict"
import {place} from "../js/place.js"

// A view's element, as far as place() looks at it.
const view = list => ({querySelector: selector => (selector === "[data-place]" ? list : null)})
const list = value => ({getAttribute: name => (name === "data-place" ? value : null)})

test("the place is what the view's list of messages carries", () => {
  assert.equal(place(view(list("dashboard:3f2a:412"))), "dashboard:3f2a:412")
})

test("a view with no such list, or none at all, has no place", () => {
  assert.equal(place(view(null)), null)
  assert.equal(place(undefined), null)
  assert.equal(place({}), null)
})
