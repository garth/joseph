// The viewers open over the page, the topmost last: the document viewer
// (markdown_viewer.js) and the image viewer (hooks.js), which can open
// over it from a picture in a document. Each says here when it opens and
// closes, so that the Android app's Back button can close the topmost one
// before it goes back a page (android.js). In a browser nothing listens,
// and a phone's back gesture closes a modal dialog itself.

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
