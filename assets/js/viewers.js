// What opens over the page, the topmost last: the document viewer
// (markdown_viewer.js) and the image viewer (hooks.js), which can open
// over it from a picture in a document; the header's overlays
// (overlay.js, widgets.js, usage_panel.js); the phone's menu
// (app_menu.js); and the conversation's topic list (topic_picker.js).
// Each says here when it opens and closes, so that the Android app's
// Back button closes the topmost one before it goes back a page
// (android.js). The name "viewers" is kept for the stack and for the
// message the page sends the app, which installed apps already know.
//
// In a browser nothing listens to the stack. A phone's back gesture
// closes a modal dialog (the viewers) itself; for the rest, layer() asks
// for a CloseWatcher where the browser has one (Chrome on Android), which
// takes the back gesture without adding to the history.

// A stack of viewers. A viewer is any object with a close() that closes
// it; it should say closed() when it closes, however that happens.
export function viewerStack() {
  const open = []
  let listener = null
  const changed = () => listener && listener(open.length > 0)

  const closed = viewer => {
    const at = open.indexOf(viewer)
    if (at === -1) return
    open.splice(at, 1)
    changed()
  }

  return {
    opened(viewer) {
      const at = open.indexOf(viewer)
      if (at !== -1) open.splice(at, 1)
      open.push(viewer)
      changed()
    },
    closed,
    // Closes the topmost viewer. Answers whether one was open.
    closeTop() {
      const top = open[open.length - 1]
      if (!top) return false
      closed(top)
      top.close()
      return true
    },
    anyOpen: () => open.length > 0,
    // `callback` hears whether any viewer is open, at each change.
    listen(callback) {
      listener = callback
    },
  }
}

export const viewers = viewerStack()

// Whether a back gesture should go to a CloseWatcher: only on a touch
// screen (a desktop's Escape would also close the layer, which already
// closes on Escape itself, and send the close twice), and never in the
// Android app, whose Back goes through the stack.
export const watchBack = (win = globalThis) =>
  typeof win.CloseWatcher === "function" &&
  !/\bJosephAndroid\//.test(win.navigator?.userAgent ?? "") &&
  (win.matchMedia?.("(pointer: coarse)").matches ?? false)

// Puts a layer that `close` closes on the stack, and, when `watch`, hands
// the browser's back gesture to it through a CloseWatcher. Answers the
// function to call when the layer has closed, however it closed. `close`
// is called at most once from here.
export function layer(close, {stack = viewers, watch = watchBack(), Watcher = globalThis.CloseWatcher} = {}) {
  let watcher = null
  let done = false
  const entry = {
    close() {
      release()
      close()
    },
  }

  const release = () => {
    if (done) return
    done = true
    stack.closed(entry)
    const was = watcher
    watcher = null
    was?.destroy()
  }

  stack.opened(entry)
  if (watch && typeof Watcher === "function") {
    try {
      watcher = new Watcher()
      watcher.onclose = () => {
        watcher = null
        if (done) return
        release()
        close()
      }
    } catch (_error) {
      // A browser that refuses one leaves Back as it was.
      watcher = null
    }
  }
  return release
}

// For a layer the browser opens and closes with JS commands, which call
// no hook: watches `attribute` on `el` and puts the layer on the stack
// while `isOpen()` says it is open. Answers the function that stops
// watching (and takes the layer off the stack).
export function followOpen(el, attribute, isOpen, close) {
  let release = null
  const check = () => {
    if (isOpen() && !release) release = layer(close)
    else if (!isOpen() && release) {
      release()
      release = null
    }
  }
  const observer = new MutationObserver(check)
  observer.observe(el, {attributes: true, attributeFilter: [attribute]})
  check()
  return () => {
    observer.disconnect()
    release?.()
    release = null
  }
}
