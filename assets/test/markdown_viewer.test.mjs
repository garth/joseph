// Tests for the pure parts of assets/js/markdown_viewer.js.
//
// Run with: node --test assets/test/
// `mix test` runs them too when node is installed
// (test/joseph_web/assets_test.exs).
import {test} from "node:test"
import assert from "node:assert/strict"
import {documentAddress, failureMessage, sizeLabel} from "../js/markdown_viewer.js"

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
