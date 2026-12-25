// The overlays a header button opens (JosephWeb.OverlayComponents: the
// workspaces and the history of conversations). Like the widgets overlay,
// the server decides when one is open and it is only in the page while it
// is. This hook moves the focus to its title (data-title) when it opens
// and gives it back when it closes, unless the user has put the focus
// somewhere else meanwhile. It goes back to what had the focus when the
// overlay opened, if that is still on the page and shown (a button on the
// page that opened it, say); else to the header's button (data-anchor);
// else, on a phone, where that button is hidden and the overlay opens
// from the menu, to the menu button (data-fallback).
//
// While it is open, Back in the Android app and the back gesture of a
// phone's browser close it, through its close button (viewers.js).
import {layer} from "./viewers.js"

//
// Closing does not wait for the server. The close button and a tap
// outside send CLOSING to the panel before they push `close`, and Esc
// does the same here, so the panel goes at once, on a phone whose
// connection has not come back yet as well: LiveView drops a push made
// while it is disconnected, and the panel used to stay until the page had
// joined again. The server still decides. When it has answered, or the
// page has joined again, a panel it still draws is shown again.
//
// A panel can also be left behind: on the page, and no longer in the
// portal's template, which is what the server draws. The server believes
// that one closed, so nothing it sends takes it away. It is removed here
// when the user closes it or the page joins again. The hooks inside it
// are not told, because LiveView calls `destroyed` only for what it
// removes itself.
const CLOSING = "joseph:overlay-closing"

export const OverlayPanel = {
  mounted() {
    this.enter()
    const active = document.activeElement
    this.opener = active && active !== document.body && !this.el.contains(active) ? active : null
    document.getElementById(this.el.dataset.title)?.focus({preventScroll: true})

    this.el.addEventListener(CLOSING, () => this.closing())
    this.el.addEventListener("phx:push:close", ({detail}) => {
      detail.lockComplete?.then(() => this.settle())
    })
    this.onKey = event => {
      // In a detail view Esc goes back to the list (root_attrs/3).
      if (event.key === "Escape" && !this.el.querySelector("[phx-hook=OverlayBack]")) this.closing()
    }
    window.addEventListener("keydown", this.onKey)
  },

  reconnected() {
    this.settle()
  },

  destroyed() {
    window.removeEventListener("keydown", this.onKey)
    this.leave()
  },

  // The layer for Back, and what the focus goes back to, while it shows.
  enter() {
    this.left = false
    this.release = layer(() => document.getElementById(this.el.dataset.closeButton)?.click())
  },

  leave() {
    if (this.left) return
    this.left = true
    this.release?.()
    const active = document.activeElement
    const lost =
      !active || active === document.body || !active.isConnected || this.el.contains(active)
    if (!lost) return
    const target = [this.opener, this.el.dataset.anchor, this.el.dataset.fallback]
      .map(item => typeof item === "string" ? document.getElementById(item) : item)
      .find(shown)
    target?.focus({preventScroll: true})
  },

  // Whether the server draws this overlay as open.
  drawn() {
    const portal = document.getElementById(this.el.dataset.portal)
    return !portal || !!portal.content.getElementById(this.el.id)
  },

  closing() {
    if (this.left) return
    if (!this.drawn()) return this.drop()
    // LiveView keeps an attribute set this way, so an update that arrives
    // before the answer leaves the panel hidden. Its hide() does nothing
    // to an element with no size, as the layer around the panel has.
    this.js().setAttribute(this.el.parentElement, "hidden", "")
    this.leave()
  },

  settle() {
    if (!this.el.isConnected) return
    if (!this.drawn()) return this.drop()
    if (!this.left) return
    this.js().removeAttribute(this.el.parentElement, "hidden")
    this.enter()
  },

  drop() {
    window.removeEventListener("keydown", this.onKey)
    this.leave()
    this.el.parentElement.remove()
  },
}

// On the page, laid out and not hidden by visibility (the phone's menu
// keeps its items laid out while it is closed).
function shown(element) {
  if (!element?.isConnected || element.getClientRects().length === 0) return false
  return element.checkVisibility?.({visibilityProperty: true}) ?? true
}

// The back button of an overlay's detail view (one memory out of the
// list, say), which the server draws only while the detail view is shown.
// While it is on the page, the detail view is a layer of its own on the
// stack, above the overlay's: the Android app's Back and a phone browser's
// back gesture press this button, which goes back to the list, and only
// the next Back closes the overlay. Esc does the same through the
// component's root (root_attrs/3).
//
// The layer goes on the stack after the hooks of the same update have
// run, so that it is above the overlay's own even when both are drawn at
// once (an address that opens the overlay on a detail view).
//
// The focus goes to the overlay's title when the detail view opens, since
// the row that was chosen has gone, and back to that row (data-return)
// when it closes, unless the user has put it somewhere else meanwhile.
//
// A detail view can have a step of its own: while a memory is edited,
// Back leaves the edit and stays on the memory. The server then changes
// the button's label, and updated() puts the layer back that the Back
// used up.
export const OverlayBack = {
  mounted() {
    let cancelled = false
    this.cancel = () => (cancelled = true)
    this.waiting = true
    queueMicrotask(() => {
      this.waiting = false
      if (cancelled) return
      this.push()
    })
    const panel = document.getElementById(this.el.dataset.panel)
    const title = panel && document.getElementById(panel.dataset.title)
    const active = document.activeElement
    if (!active || active === document.body || !active.isConnected || !panel?.contains(active)) {
      title?.focus({preventScroll: true})
    }
  },

  push() {
    this.release = layer(() => {
      this.release = null
      this.el.click()
    })
  },

  updated() {
    if (!this.release && !this.waiting && this.el.isConnected) this.push()
  },

  destroyed() {
    this.cancel?.()
    this.release?.()
    const back = this.el.dataset.return
    if (!back) return
    // The list is drawn in the same update; give it a frame.
    requestAnimationFrame(() => {
      const active = document.activeElement
      const panel = document.getElementById(this.el.dataset.panel)
      const lost = !active || active === document.body || !active.isConnected || active === panel?.querySelector("h2")
      if (lost) document.getElementById(back)?.focus({preventScroll: false})
    })
  },
}
