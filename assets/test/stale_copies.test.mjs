// The parts of stale_copies.js that need no browser: which copies are
// thrown away, when the guard looks, and that app.js gives the guard to
// its LiveSocket. stale_copies_dom.test.mjs runs it against LiveView's own
// client.
import {test} from "node:test"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

import {dropUnlocked, staleCopyGuard} from "../js/stale_copies.js"

const LOCK = "data-phx-ref-lock"

// An element as far as the guard looks at one.
function element({locked = false, copy = false, others = true} = {}) {
  const el = {hasAttribute: name => name === LOCK && el.locked, locked}
  if (others || copy) el.phxPrivate = others ? {view: "kept"} : {}
  if (copy) el.phxPrivate[LOCK] = {copyOf: el}
  return el
}

const hasCopy = el => Boolean(el.phxPrivate && LOCK in el.phxPrivate)

test("a copy goes when its element is not locked, and only then", () => {
  const left = element({copy: true})
  const inUse = element({locked: true, copy: true})
  const plain = element()
  const bare = element({others: false})

  // An element can be named more than once, and is counted once.
  assert.equal(dropUnlocked([left, inUse, plain, bare, left]), 1)

  assert.equal(hasCopy(left), false)
  // What else LiveView keeps on the element stays.
  assert.deepEqual(left.phxPrivate, {view: "kept"})
  assert.equal(hasCopy(inUse), true)
  assert.deepEqual(plain.phxPrivate, {view: "kept"})
  assert.equal("phxPrivate" in bare, false)
  assert.equal(dropUnlocked([]), 0)
})

// A MutationObserver as far as the guard uses one. The test says which
// elements' locks have changed, and delivers them as the browser would.
class Observer {
  static made = []
  constructor(callback) {
    this.callback = callback
    this.records = []
    Observer.made.push(this)
  }
  observe(target, options) {
    this.watched = {target, options}
  }
  takeRecords() {
    return this.records.splice(0)
  }
  changed(...elements) {
    this.records.push(...elements.map(target => ({type: "attributes", attributeName: LOCK, target})))
  }
  deliver() {
    this.callback(this.takeRecords(), this)
  }
}

function guard() {
  const doc = {}
  const onPatchStart = staleCopyGuard(doc, Observer)
  return {doc, onPatchStart, observer: Observer.made.at(-1)}
}

test("the guard watches the lock on every element of the page", () => {
  const {doc, observer} = guard()

  assert.equal(observer.watched.target, doc)
  assert.deepEqual(observer.watched.options, {attributes: true, attributeFilter: [LOCK], subtree: true})
})

test("before a change to the page, the guard looks at locks the observer has not heard of yet", () => {
  const {onPatchStart, observer} = guard()
  // A join has just taken this lock off and is about to draw the page.
  const left = element({copy: true})
  // This element was locked a moment ago and has a copy that is in use.
  const inUse = element({locked: true, copy: true})
  observer.changed(left, inUse)

  // LiveSocket calls it with the element it is about to change.
  onPatchStart({})

  assert.equal(hasCopy(left), false)
  assert.equal(hasCopy(inUse), true)
  assert.deepEqual(observer.records, [])
})

test("a lock that is put on again before the guard has looked keeps the copy, so the guard must look first", () => {
  // What goes wrong when the guard is not called before the page is drawn:
  // the hook locks its element again in reconnected(), and the old copy
  // then looks like one in use.
  const {observer} = guard()
  const relocked = element({copy: true})
  observer.changed(relocked)
  relocked.locked = true
  observer.changed(relocked)

  observer.deliver()

  assert.equal(hasCopy(relocked), true)
})

test("the observer's own call throws a left copy away when nothing is drawn", () => {
  // A join that first sends a form's values again takes the locks off and
  // then waits. An event in that time would lock its element again.
  const {observer} = guard()
  const left = element({copy: true})
  observer.changed(left)

  observer.deliver()

  assert.equal(hasCopy(left), false)
})

test("app.js gives the guard to the LiveSocket it connects", () => {
  // Review of #297, point 4: the browser tests build a LiveSocket of their
  // own, so they pass whether or not the app's has the guard.
  const app = readFileSync(new URL("../js/app.js", import.meta.url), "utf8")

  assert.match(app, /^import \{staleCopyGuard\} from "\.\/stale_copies"$/m)
  // One LiveSocket, and the guard among its options as the browser tests
  // give it to theirs.
  assert.equal(app.match(/new LiveSocket\(/g)?.length, 1)
  const start = app.indexOf("new LiveSocket(")
  const options = app.slice(start, app.indexOf("\n})", start))
  assert.match(options, /^  dom: \{onPatchStart: staleCopyGuard\(\)\},$/m)

  const fixture = readFileSync(new URL("./stale_copies_dom.test.mjs", import.meta.url), "utf8")
  assert.ok(fixture.includes("{onPatchStart: staleCopyGuard()}"))
})
