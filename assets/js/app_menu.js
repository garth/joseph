// The phone's menu (JosephWeb.Layouts.app_menu/1) opens and closes in the
// browser. It is hidden from the sm width up, so when the window grows past
// that (a phone turned to landscape) while it is open, it is closed the
// normal way: that clears data-open and aria-expanded and gives the focus
// back. Otherwise the menu would be open again, and the focus stack one
// entry longer, when the window shrinks.
//
// While it is open, Back in the Android app and a phone browser's back
// gesture close it (viewers.js).

import {followOpen} from "./viewers.js"

export const AppMenu = {
  mounted() {
    this.query = window.matchMedia("(min-width: 40rem)")
    // The hook sits on the scrim, which opens and closes with the menu.
    this.changed = event => {
      const menu = document.getElementById("app-menu")
      const close = menu && menu.getAttribute("data-close")
      if (event.matches && menu.hasAttribute("data-open") && close) {
        window.liveSocket.execJS(menu, close)
      }
    }
    this.query.addEventListener("change", this.changed)
    this.unfollow = followOpen(this.el, "data-open", () => this.el.hasAttribute("data-open"), () => {
      const menu = document.getElementById("app-menu")
      const close = menu?.getAttribute("data-close")
      if (close) window.liveSocket.execJS(menu, close)
    })
  },

  destroyed() {
    this.unfollow?.()
    this.query.removeEventListener("change", this.changed)
  }
}
