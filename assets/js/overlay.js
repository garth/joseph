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

export const OverlayPanel = {
  mounted() {
    this.release = layer(() => document.getElementById(this.el.dataset.closeButton)?.click())
    const active = document.activeElement
    this.opener = active && active !== document.body && !this.el.contains(active) ? active : null
    document.getElementById(this.el.dataset.title)?.focus({preventScroll: true})
  },

  destroyed() {
    this.release?.()
    const active = document.activeElement
    const lost = !active || active === document.body || !active.isConnected
    if (!lost) return
    const target = [this.opener, this.el.dataset.anchor, this.el.dataset.fallback]
      .map(item => typeof item === "string" ? document.getElementById(item) : item)
      .find(shown)
    target?.focus({preventScroll: true})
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
