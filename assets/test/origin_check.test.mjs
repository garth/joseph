// Tests for assets/js/origin_check.js, the warning a page shows when the
// server will refuse its origin.
//
// Run with: node --test assets/test/
import {test} from "node:test"
import assert from "node:assert/strict"
import {checkOrigin, listed, refused, warning} from "../js/origin_check.js"

test("the server's origins are read from the meta tag", () => {
  assert.deepEqual(listed("https://a.example  http://localhost:4000"), ["https://a.example", "http://localhost:4000"])
  assert.equal(listed(""), null)
  assert.equal(listed(undefined), null)
})

test("only an origin the server did not name is refused", () => {
  const origins = ["https://joseph.example", "http://localhost:4000"]
  assert.equal(refused("https://joseph.example", origins), false)
  assert.equal(refused("http://localhost:4000", origins), false)
  assert.equal(refused("http://joseph.example", origins), true)
  assert.equal(refused("https://joseph.example:8443", origins), true)
  // Without the tag, as in development, nothing is refused.
  assert.equal(refused("http://anything", null), false)
})

test("the warning names both origins and what to change", () => {
  const origins = ["https://joseph.example"]
  const app = warning({here: "http://10.0.0.5:4000", origins, app: true})
  assert.match(app.text, /built for http:\/\/10\.0\.0\.5:4000/)
  assert.match(app.text, /-Pjoseph\.url=https:\/\/joseph\.example/)
  assert.match(app.text, /add http:\/\/10\.0\.0\.5:4000 to services\.joseph\.origins/)

  const page = warning({here: "http://10.0.0.5:4000", origins: ["https://a", "https://b"], app: false})
  assert.match(page.text, /open at http:\/\/10\.0\.0\.5:4000/)
  assert.match(page.text, /only accepts https:\/\/a or https:\/\/b/)
  assert.match(page.text, /Open it at https:\/\/a/)
  assert.doesNotMatch(page.text, /Pjoseph/)
})

// Just enough of a document for checkOrigin.
const fakeDocument = content => {
  const added = []
  const element = () => ({
    attributes: {},
    children: [],
    setAttribute(name, value) {
      this.attributes[name] = value
    },
    append(...items) {
      this.children.push(...items)
    },
  })
  return {
    added,
    querySelector: () => (content === null ? null : {getAttribute: () => content}),
    getElementById: id => added.find(item => item.id === id) ?? null,
    createElement: element,
    body: {prepend: item => added.push(item)},
  }
}

test("the page shows the warning once, as an alert, only when refused", () => {
  const doc = fakeDocument("https://joseph.example")
  assert.equal(checkOrigin({doc, here: "https://joseph.example"}), false)
  assert.equal(doc.added.length, 0)

  assert.equal(checkOrigin({doc, here: "http://localhost:4000"}), true)
  assert.equal(checkOrigin({doc, here: "http://localhost:4000"}), true)
  assert.equal(doc.added.length, 1)
  const [box] = doc.added
  assert.equal(box.id, "origin-warning")
  assert.equal(box.attributes.role, "alert")
  assert.match(box.children[1].textContent, /http:\/\/localhost:4000/)

  const none = fakeDocument(null)
  assert.equal(checkOrigin({doc: none, here: "http://localhost:4000"}), false)
})
