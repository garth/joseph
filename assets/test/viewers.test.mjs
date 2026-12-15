// Tests for assets/js/viewers.js, the viewers open over the page that the
// Android app's Back button closes.
//
// Run with: node --test assets/test/
import {test} from "node:test"
import assert from "node:assert/strict"
import {layer, viewerStack, watchBack} from "../js/viewers.js"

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

// A CloseWatcher as the browser gives one: `request()` stands for the
// back gesture.
class FakeWatcher {
  static made = []
  constructor() {
    this.destroyed = false
    FakeWatcher.made.push(this)
  }
  destroy() {
    this.destroyed = true
  }
  request() {
    if (!this.destroyed && this.onclose) this.onclose()
  }
}

test("a layer is on the stack until it closes, and Back closes it once", () => {
  const stack = viewerStack()
  const heard = []
  stack.listen(open => heard.push(open))
  let closes = 0
  const release = layer(() => closes++, {stack, watch: false})
  assert.equal(stack.anyOpen(), true)

  assert.equal(stack.closeTop(), true)
  assert.equal(closes, 1)
  assert.equal(stack.anyOpen(), false)
  // The hook says it closed when the server takes it away.
  release()
  assert.deepEqual(heard, [true, false])
  assert.equal(stack.closeTop(), false)
  assert.equal(closes, 1)
})

test("an overlay opened over a viewer closes first, and the menu over both before it", () => {
  const stack = viewerStack()
  const log = []
  const documentViewer = viewer(stack, log, "document")
  stack.opened(documentViewer)
  layer(() => log.push("overlay"), {stack, watch: false})
  layer(() => log.push("menu"), {stack, watch: false})
  stack.closeTop()
  stack.closeTop()
  stack.closeTop()
  assert.deepEqual(log, ["menu", "overlay", "document"])
})

test("a layer closed another way leaves the stack and its watcher", () => {
  FakeWatcher.made = []
  const stack = viewerStack()
  let closes = 0
  const release = layer(() => closes++, {stack, watch: true, Watcher: FakeWatcher})
  const [watcher] = FakeWatcher.made
  release()
  release()
  assert.equal(stack.anyOpen(), false)
  assert.equal(watcher.destroyed, true)
  watcher.request()
  assert.equal(closes, 0)
})

test("the browser's back gesture closes a layer through its watcher", () => {
  FakeWatcher.made = []
  const stack = viewerStack()
  let closes = 0
  const release = layer(() => closes++, {stack, watch: true, Watcher: FakeWatcher})
  FakeWatcher.made[0].request()
  assert.equal(closes, 1)
  assert.equal(stack.anyOpen(), false)
  release()
  assert.equal(closes, 1)

  // Closed by the stack (the app's Back), the watcher goes too.
  layer(() => closes++, {stack, watch: true, Watcher: FakeWatcher})
  stack.closeTop()
  assert.equal(FakeWatcher.made[1].destroyed, true)
  FakeWatcher.made[1].request()
  assert.equal(closes, 2)
})

test("a watcher the browser refuses leaves Back to the stack", () => {
  const stack = viewerStack()
  const Refusing = function () {
    throw new Error("NotAllowedError")
  }
  let closes = 0
  layer(() => closes++, {stack, watch: true, Watcher: Refusing})
  assert.equal(stack.closeTop(), true)
  assert.equal(closes, 1)
})

test("the back gesture is watched only on a touch screen, outside the app", () => {
  const win = ({coarse = true, agent = "Mozilla/5.0 Chrome/131", watcher = FakeWatcher} = {}) => ({
    CloseWatcher: watcher,
    navigator: {userAgent: agent},
    matchMedia: () => ({matches: coarse}),
  })
  assert.equal(watchBack(win()), true)
  assert.equal(watchBack(win({coarse: false})), false)
  assert.equal(watchBack(win({agent: "Mozilla/5.0 Chrome/131 JosephAndroid/1.0"})), false)
  assert.equal(watchBack(win({watcher: null})), false)
})
