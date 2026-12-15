// The usage panel (JosephWeb.UsageComponent): a dialog over the page that
// the usage button in the header opens. The server decides when it is
// open; the panel is only in the page while it is. This hook places it
// under the button on a wide screen (on a phone the style sheet makes it
// a sheet from the bottom and ignores the place), moves the focus to its
// title when it opens, and gives the focus back to the button when it
// closes, unless the user has put the focus somewhere else meanwhile.
//
// The place is written on the panel as --usage-top and --usage-right.
// LiveView takes away a style it did not render when it next draws an
// element, so the hook has it leave the panel's style alone.
//
// Back in the Android app and a phone browser's back gesture close it
// (viewers.js).

import {layer} from "./viewers.js"

// Where the panel goes: `gap` pixels under the header bar, with its right
// edge at the button's and never closer than `gutter` to the window's.
// Rects are {bottom, right}; numbers are pixels.
export const placement = ({button, bar, width, gutter, gap = 8}) => ({
  top: Math.round((bar ?? button).bottom + gap),
  right: Math.round(Math.max(gutter, width - button.right)),
})

const gutterOf = root => {
  const value = parseFloat(getComputedStyle(root).getPropertyValue("--app-gutter"))
  // --app-gutter is in rem.
  const rem = parseFloat(getComputedStyle(root).fontSize) || 16
  return Number.isFinite(value) ? value * rem : 8
}

export const UsagePanel = {
  mounted() {
    this.release = layer(() => document.getElementById("usage-close")?.click())
    this.button = document.getElementById(this.el.dataset.anchor)
    this.place = () => {
      if (!this.button) return
      const root = document.documentElement
      const {top, right} = placement({
        button: this.button.getBoundingClientRect(),
        bar: document.getElementById("app-bar")?.getBoundingClientRect(),
        width: root.clientWidth,
        gutter: gutterOf(root),
      })
      // On the panel itself: a custom property on <html> is handed down
      // to every element of the page.
      this.el.style.setProperty("--usage-top", `${top}px`)
      this.el.style.setProperty("--usage-right", `${right}px`)
    }
    // LiveView leaves the panel's style as the hook left it.
    this.js().ignoreAttributes(this.el, ["style"])
    this.place()
    window.addEventListener("resize", this.place)
    document.getElementById("usage-title")?.focus({preventScroll: true})
  },

  destroyed() {
    this.release?.()
    window.removeEventListener("resize", this.place)
    const active = document.activeElement
    const lost = !active || active === document.body || !active.isConnected
    if (lost && this.button?.isConnected) this.button.focus({preventScroll: true})
  },
}
