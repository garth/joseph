import {test} from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {place} from "../js/place.js"

// A view's element, as far as place() looks at it.
const view = list => ({querySelector: selector => (selector === "[data-place]" ? list : null)})
const list = value => ({getAttribute: name => (name === "data-place" ? value : null)})

test("the place is what the view's list of messages carries", () => {
  assert.equal(place(view(list("dashboard:3f2a:412"))), "dashboard:3f2a:412")
})

test("a page that holds the end says so only for a reader who is at the end", () => {
  // Second review of #299, point 2: it said so wherever the reader was,
  // and the server then kept the last messages and not the reader's.
  const page = scrollTop => ({scrollHeight: 2000, clientHeight: 400, scrollTop})
  const held = view(list("history:3f2a:412:end"))
  assert.equal(place(held, page(1600)), "history:3f2a:412:end")
  assert.equal(place(held, page(1570)), "history:3f2a:412:end")
  assert.equal(place(held, page(500)), "history:3f2a:412")
  // A page that does not hold the end has nothing to leave out.
  assert.equal(place(view(list("history:3f2a:412")), page(500)), "history:3f2a:412")
  assert.equal(place(view(list("dashboard:3f2a:412")), page(500)), "dashboard:3f2a:412")
})

test("a view with no such list, or none at all, has no place", () => {
  assert.equal(place(view(null)), null)
  assert.equal(place(undefined), null)
  assert.equal(place({}), null)
})

test("app.js sends the place with every join of the LiveSocket it connects", () => {
  // Review of #299, point 5: nothing failed when app.js did not send it.
  // The browser tests build a LiveSocket of their own, so they pass
  // whatever the app gives to its own.
  const app = readFileSync(new URL("../js/app.js", import.meta.url), "utf8")

  assert.match(app, /^import \{place\} from "\.\/place"$/m)
  // One LiveSocket, whose parameters are worked out at each join, for the
  // view that joins, with the place among them as the browser tests give
  // it to theirs.
  assert.equal(app.match(/new LiveSocket\(/g)?.length, 1)
  const start = app.indexOf("new LiveSocket(")
  const options = app.slice(start, app.indexOf("\n})", start))
  assert.match(options, /^  params: view => \(\{.*\bplace: place\(view\)[,}]/m)

  const fixture = readFileSync(new URL("./place_dom.test.mjs", import.meta.url), "utf8")
  assert.ok(fixture.includes("params: view => ({place: place(view)})"))
})
