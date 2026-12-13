// Tests for assets/js/viewers.js, the viewers open over the page that the
// Android app's Back button closes.
//
// Run with: node --test assets/test/
import {test} from "node:test"
import assert from "node:assert/strict"
import {viewerStack} from "../js/viewers.js"

// A viewer that says it has closed, as the hooks do from close().
const viewer = (stack, log, name) => {
  const self = {
    close() {
      log.push(name)
      stack.closed(self)
    },
  }
  return self
}

test("Back closes the topmost viewer first, then the one under it", () => {
  const stack = viewerStack()
  const heard = []
  const closedLog = []
  stack.listen(open => heard.push(open))
  const documentViewer = viewer(stack, closedLog, "document")
  const imageViewer = viewer(stack, closedLog, "image")

  stack.opened(documentViewer)
  stack.opened(imageViewer)
  assert.equal(stack.closeTop(), true)
  assert.deepEqual(closedLog, ["image"])
  assert.equal(stack.anyOpen(), true)

  assert.equal(stack.closeTop(), true)
  assert.deepEqual(closedLog, ["image", "document"])
  assert.equal(stack.anyOpen(), false)

  // With nothing open, Back is not the page's.
  assert.equal(stack.closeTop(), false)
  assert.deepEqual(heard, [true, true, true, false])
})

test("a viewer closed some other way leaves the stack", () => {
  const stack = viewerStack()
  const heard = []
  stack.listen(open => heard.push(open))
  const documentViewer = viewer(stack, [], "document")
  const imageViewer = viewer(stack, [], "image")

  stack.opened(documentViewer)
  stack.opened(imageViewer)
  // Escape on the picture.
  stack.closed(imageViewer)
  stack.closed(imageViewer)
  assert.equal(stack.anyOpen(), true)

  // A viewer opened again moves to the top.
  stack.opened(imageViewer)
  stack.opened(documentViewer)
  const log = []
  documentViewer.close = () => log.push("document")
  stack.closeTop()
  assert.deepEqual(log, ["document"])
  assert.deepEqual(heard, [true, true, true, true, true, true])
})
