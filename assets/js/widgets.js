// The widgets overlay (JosephWeb.WidgetsComponent) and the times on its
// cards (JosephWeb.WidgetComponents).

import {duration} from "./hooks"
import {whenText} from "./widget_time"

// The overlay: a dialog over the page that the widgets button in the
// header opens. The server decides when it is open, and it is only in the
// page while it is. The style sheet places it: under the header on a wide
// screen, a sheet from the bottom on a phone. This hook moves the focus to
// its title when it opens, and gives the focus back to the button when it
// closes, unless the user has put the focus somewhere else meanwhile.
export const WidgetsPanel = {
  mounted() {
    this.button = document.getElementById(this.el.dataset.anchor)
    document.getElementById("widgets-title")?.focus({preventScroll: true})
  },

  destroyed() {
    const active = document.activeElement
    const lost = !active || active === document.body || !active.isConnected
    if (lost && this.button?.isConnected) this.button.focus({preventScroll: true})
  },
}

// A time on a card, counted in the browser from `datetime`: "in 3 d 4 h"
// or "2 h 05 min ago", or with data-style="countdown", "3 d 4 h to go"
// and "Reached". relative/3 on the server writes the same words for the
// page as it first arrives. The text is worked out again from the clock
// each minute and when the tab is shown again.
export const WidgetTime = {
  mounted() {
    this.wake = () => document.visibilityState === "visible" && this.show()
    document.addEventListener("visibilitychange", this.wake)
    this.show()
  },
  updated() {
    this.show()
  },
  destroyed() {
    clearTimeout(this.timer)
    document.removeEventListener("visibilitychange", this.wake)
  },
  show() {
    clearTimeout(this.timer)
    const at = new Date(this.el.dateTime)
    if (isNaN(at)) return
    const seconds = Math.round((at - new Date()) / 1000)
    this.el.textContent = whenText(seconds, this.el.dataset.style, duration)
    this.el.title = at.toLocaleString()
    this.timer = setTimeout(() => this.show(), seconds < 60 && seconds > -60 ? 1000 : 60000)
  },
}
