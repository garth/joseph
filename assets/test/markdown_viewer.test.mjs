// Tests for the pure parts of assets/js/markdown_viewer.js.
//
// Run with: node --test assets/test/
// `mix test` runs them too when node is installed
// (test/joseph_web/assets_test.exs).
import {test} from "node:test"
import assert from "node:assert/strict"
import {documentAddress, failureMessage, nextStop, safeDecode, sizeLabel} from "../js/markdown_viewer.js"

const page = "https://joseph.example/sessions/1"
const id = "0b0c4f0e-6a56-4f0e-9d0c-3d1f8a1b2c3d"

test("a document's file address becomes the address of its rendering", () => {
  assert.deepEqual(documentAddress(`/files/${id}/notes.md`, page), {
    address: `/documents/${id}/notes.md`,
    anchor: null,
  })
  assert.deepEqual(documentAddress(`https://joseph.example/files/${id}/plans/the%20plan.MD`, page), {
    address: `/documents/${id}/plans/the%20plan.MD`,
    anchor: null,
  })
  assert.equal(documentAddress(`/files/${id}/a.markdown`, page).address, `/documents/${id}/a.markdown`)
})

test("a heading named after # is where the document opens", () => {
  assert.equal(documentAddress(`/files/${id}/notes.md#md-part-2`, page).anchor, "md-part-2")
  assert.equal(documentAddress(`/files/${id}/notes.md#`, page).anchor, null)
})

test("anything but a task's Markdown file on this server is left alone", () => {
  for (const href of [
    `/files/${id}/report.html`,
    `/files/${id}/`,
    `/files/${id}`,
    "/settings",
    `https://evil.example/files/${id}/notes.md`,
    `/uploads/${id}/notes.md`,
    "javascript:alert(1)",
  ]) {
    assert.equal(documentAddress(href, page), null, href)
  }
})

test("sizes are given in words", () => {
  assert.equal(sizeLabel(512), "512 bytes")
  assert.equal(sizeLabel(20 * 1024), "20 KB")
  assert.equal(sizeLabel(3.5 * 1024 * 1024), "3.5 MB")
  assert.equal(sizeLabel(undefined), "")
})

test("a document that cannot be shown says why", () => {
  assert.equal(
    failureMessage(413, {error: "too_large", size: 3 * 1024 * 1024, limit: 1024 * 1024}),
    "This document is too large to show here (3.0 MB; the limit is 1.0 MB). Open it as it is or download it.",
  )
  assert.equal(
    failureMessage(413, null),
    "This document is too large to show here. Open it as it is or download it.",
  )
  assert.match(failureMessage(422, {error: "not_text"}), /not text/)
  assert.match(failureMessage(404, {error: "not_found"}), /not there any more/)
  // A login page in place of the document, or no answer at all.
  assert.match(failureMessage(200, null), /could not be loaded/)
  assert.match(failureMessage(undefined, null), /could not be loaded/)
})

test("a % that begins no escape is kept as it is", () => {
  assert.equal(safeDecode("100%.md"), "100%.md")
  assert.equal(safeDecode("100%25.md"), "100%.md")
  assert.equal(safeDecode("a%20b"), "a b")
  assert.equal(documentAddress(`/files/${id}/100%.md#50%`, page).anchor, "50%")
  assert.equal(documentAddress(`/files/${id}/100%.md`, page).address, `/documents/${id}/100%.md`)
})

// Stand-ins for elements, at places in the document, with
// compareDocumentPosition's preceding (2) and following (4) bits.
const at = place => ({
  place,
  compareDocumentPosition: other => (other.place < place ? 2 : other.place > place ? 4 : 0),
})

test("Tab goes round the dialog's controls from wherever the focus is", () => {
  const stops = [at(1), at(2), at(5)]
  const [first, second, last] = stops

  assert.equal(nextStop(stops, first, false), second)
  assert.equal(nextStop(stops, last, false), first)
  assert.equal(nextStop(stops, first, true), last)
  assert.equal(nextStop(stops, second, true), first)

  // A heading the viewer moved to, between two controls or after the last.
  assert.equal(nextStop(stops, at(3), false), last)
  assert.equal(nextStop(stops, at(3), true), second)
  assert.equal(nextStop(stops, at(9), false), first)
  assert.equal(nextStop(stops, at(9), true), last)
  assert.equal(nextStop(stops, at(0), true), last)

  // The focus outside the dialog, or nothing to go to.
  assert.equal(nextStop(stops, null, false), first)
  assert.equal(nextStop(stops, null, true), last)
  assert.equal(nextStop([], at(3), false), null)
})
