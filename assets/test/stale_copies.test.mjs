// The parts of stale_copies.js that need no browser: which message from
// the socket says that a view has joined, and which elements' copies are
// thrown away then. stale_copies_dom.test.mjs runs it against LiveView's
// own client.
import {test} from "node:test"
import assert from "node:assert/strict"

import {dropCopies, dropStaleCopies, joined} from "../js/stale_copies.js"

const reply = (over = {}) => ({
  join_ref: "4",
  ref: "4",
  topic: "lv:phx-view",
  event: "phx_reply",
  payload: {status: "ok", response: {}},
  ...over,
})

test("only the reply to a LiveView's join counts as joined", () => {
  assert.equal(joined(reply()), true)

  // The reply to an event carries the join's reference and one of its own.
  assert.equal(joined(reply({ref: "9"})), false)
  // A change the server sends has no reference.
  assert.equal(joined(reply({ref: null, event: "diff"})), false)
  assert.equal(joined(reply({ref: undefined, join_ref: undefined})), false)
  // A join that was refused joins nothing.
  assert.equal(joined(reply({payload: {status: "error", response: {reason: "stale"}}})), false)
  // Another channel of the same socket, such as the terminal's.
  assert.equal(joined(reply({topic: "terminal:1"})), false)
  assert.equal(joined(reply({topic: "phoenix"})), false)
  assert.equal(joined(null), false)
})

// An element as far as dropCopies looks at one.
function element(id, {copy = false, teleported = null, children = []} = {}) {
  const el = {
    id,
    children,
    getAttribute: name => (name === "data-phx-teleported" ? teleported : null),
    querySelectorAll: selector => {
      const all = children.flatMap(child => [child, ...child.querySelectorAll("*")])
      return selector === "*" ? all : all.filter(child => child.getAttribute("data-phx-teleported") !== null)
    },
  }
  if (copy) el.phxPrivate = {"data-phx-ref-lock": {copyOf: id}, view: "kept"}
  return el
}

const document = body => ({
  getElementById: id => [body, ...body.querySelectorAll("*")].find(el => el.id === id) || null,
  querySelectorAll: selector => body.querySelectorAll(selector),
})

const hasCopy = el => Boolean(el.phxPrivate && "data-phx-ref-lock" in el.phxPrivate)

test("the copies of a view's elements are thrown away, and nothing else", () => {
  const inner = element("messages", {copy: true})
  const plain = element("plain")
  const view = element("phx-view", {copy: true, children: [inner, plain]})
  const portal = element("portal", {teleported: "phx-view", children: [element("form", {copy: true})]})
  const other = element("phx-other", {children: [element("theirs", {copy: true})]})
  const theirPortal = element("their-portal", {teleported: "phx-other", copy: true})
  const doc = document(element("body", {children: [view, portal, other, theirPortal]}))

  assert.equal(dropCopies("phx-view", doc), 3)

  assert.equal(hasCopy(view), false)
  assert.equal(hasCopy(inner), false)
  assert.equal(hasCopy(portal.children[0]), false)
  // What else LiveView keeps on an element stays.
  assert.equal(view.phxPrivate.view, "kept")
  assert.equal(plain.phxPrivate, undefined)
  // Another view's copies are its own.
  assert.equal(hasCopy(other.children[0]), true)
  assert.equal(hasCopy(theirPortal), true)

  assert.equal(dropCopies("phx-view", doc), 0)
  assert.equal(dropCopies("phx-gone", doc), 0)
})

test("the copies go when a view of the socket has joined", () => {
  const view = element("phx-view", {copy: true})
  const doc = document(element("body", {children: [view]}))
  const callbacks = []
  dropStaleCopies({socket: {onMessage: callback => callbacks.push(callback)}}, doc)
  assert.equal(callbacks.length, 1)

  callbacks[0](reply({ref: "9"}))
  assert.equal(hasCopy(view), true)

  callbacks[0](reply())
  assert.equal(hasCopy(view), false)
})
