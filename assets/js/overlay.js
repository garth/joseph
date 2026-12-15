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
