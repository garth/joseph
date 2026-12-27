// Tests for the OverlayBack hook (assets/js/overlay.js): an overlay's
// detail view is a layer of its own, above the overlay's, so Back goes
// from the detail view to the list before it closes the overlay.
//
// Run with: node --test assets/test/
import {test} from "node:test"
import assert from "node:assert/strict"
import {viewers} from "../js/viewers.js"
import {OverlayBack, OverlayPanel} from "../js/overlay.js"

// Just enough of a document for the two hooks.
function page() {
  const elements = {}
  const doc = {
    activeElement: null,
    body: {},
    getElementById: id => elements[id] ?? null,
  }
  const element = (id, extra = {}) => {
    const el = {
      id,
      isConnected: true,
      dataset: {},
      clicks: 0,
      focus() {
        doc.activeElement = el
      },
      click() {
        el.clicks++
      },
      contains: other => other === el,
      getClientRects: () => [{}],
      addEventListener() {},
      ...extra,
    }
    elements[id] = el
    return el
  }
  doc.body = element("body")
  doc.activeElement = doc.body
  globalThis.document = doc
  globalThis.window = {addEventListener() {}, removeEventListener() {}}
  globalThis.requestAnimationFrame = fn => fn()
  return {doc, element}
}

const hook = (definition, el) => Object.assign(Object.create(definition), {el})

test("Back closes the detail view first, then the overlay", async () => {
  const {doc, element} = page()
  const title = element("memories-title")
  const close = element("memories-close")
  const panel = element("memories-panel", {
    dataset: {title: "memories-title", closeButton: "memories-close"},
    contains: other => other === title || other === close,
    querySelector: () => title,
  })
  const row = element("memories-entry-a-link")
  const back = element("memories-back", {dataset: {panel: "memories-panel", return: "memories-entry-a-link"}})

  // Both drawn in one update, the detail view's button first, as an
  // address that opens the overlay on one memory does.
  const backHook = hook(OverlayBack, back)
  backHook.mounted()
  const panelHook = hook(OverlayPanel, panel)
  panelHook.mounted()
  await Promise.resolve()

  assert.equal(viewers.closeTop(), true)
  assert.equal(back.clicks, 1)
  assert.equal(close.clicks, 0)

  // The server draws the list again: the button goes, and the focus goes
  // back to the row the detail view was opened from.
  doc.activeElement = doc.body
  backHook.destroyed()
  assert.equal(doc.activeElement, row)

  assert.equal(viewers.closeTop(), true)
  assert.equal(close.clicks, 1)
  panelHook.destroyed()
  assert.equal(viewers.anyOpen(), false)
})

test("a step inside the detail view puts the layer back for the next Back", async () => {
  const {element} = page()
  const close = element("z-close")
  const panel = element("z-panel", {dataset: {title: "z-title", closeButton: "z-close"}, contains: () => false})
  const back = element("z-back", {dataset: {panel: "z-panel"}})
  const panelHook = hook(OverlayPanel, panel)
  panelHook.mounted()
  const backHook = hook(OverlayBack, back)
  backHook.mounted()
  // An update before the layer is up adds no second one.
  backHook.updated()
  await Promise.resolve()

  // Back leaves the edit; the server relabels the button, still there.
  assert.equal(viewers.closeTop(), true)
  assert.equal(back.clicks, 1)
  backHook.updated()

  // So the next Back is the detail view's again, not the overlay's.
  assert.equal(viewers.closeTop(), true)
  assert.equal(back.clicks, 2)
  assert.equal(close.clicks, 0)
  backHook.destroyed()
  panelHook.destroyed()
  assert.equal(viewers.anyOpen(), false)
})

test("a detail view that goes before its layer was put up leaves nothing behind", async () => {
  const {element} = page()
  element("x-panel", {dataset: {title: "x-title"}, contains: () => false})
  const back = element("x-back", {dataset: {panel: "x-panel"}})
  const backHook = hook(OverlayBack, back)
  backHook.mounted()
  backHook.destroyed()
  await Promise.resolve()
  assert.equal(viewers.anyOpen(), false)
})

test("the focus goes to the overlay's title when the detail view opens", () => {
  const {doc, element} = page()
  const title = element("y-title")
  element("y-panel", {dataset: {title: "y-title"}, contains: () => false})
  const back = element("y-back", {dataset: {panel: "y-panel"}})
  const backHook = hook(OverlayBack, back)
  backHook.mounted()
  assert.equal(doc.activeElement, title)
  backHook.destroyed()
})
