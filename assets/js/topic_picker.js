// The topic picker (JosephWeb.DashboardLive): the list of the
// conversation's topics that the button in the conversation's toolbar opens.
// The button's JS commands open and close it, and LiveView keeps what
// they did across redraws. This hook does the rest in the browser:
//
// - drops the list down under the button at every width, as a select
//   list does, through --topics-top, --topics-left and --topics-max-height
//   on the panel, whose style LiveView is told to leave alone; it places
//   it again when the window or its visible part changes size or anything
//   scrolls while it is open;
// - moves the focus to the chosen option when the list opens;
// - arrow keys, Home and End move between the options, and a letter goes
//   to the next topic that begins with it;
// - Escape closes the list and gives the focus back to the button, and a
//   click outside the list and the button closes it;
// - while the list is open, Back in the Android app and a phone browser's
//   back gesture close it (viewers.js).

import {followOpen} from "./viewers.js"

// Where the list goes: `gap` pixels under the toolbar the button sits in
// (`bar`, or the button itself), with its left edge at the button's and
// never closer than the margins to the window's sides, and no taller than
// `maxHeight` or what is left of the visible window under it, keeping
// `margins.bottom` clear. Rects are {bottom, left}; `view` is the visible
// part of the window as {width, bottom}; numbers are pixels.
export const placement = ({button, bar, view, panelWidth, margins, maxHeight = 448, gap = 6}) => {
  const top = Math.round((bar ?? button).bottom + gap)
  const room = view.width - panelWidth - margins.right
  const left = Math.round(Math.max(margins.left, Math.min(button.left, room)))
  const height = Math.floor(Math.min(maxHeight, view.bottom - margins.bottom - top))
  return {top, left, maxHeight: Math.max(height, 132)}
}

// The option a key moves to, from the one at `index` among `labels`; -1
// for the first. `null` when the key moves nowhere.
export const target = (key, index, labels) => {
  const last = labels.length - 1
  if (last < 0) return null
  if (key === "ArrowDown") return Math.min(index + 1, last)
  if (key === "ArrowUp") return Math.max(index - 1, 0)
  if (key === "Home") return 0
  if (key === "End") return last
  if (key.length === 1 && /\S/.test(key)) {
    const letter = key.toLocaleLowerCase()
    for (let step = 1; step <= labels.length; step++) {
      const at = (index + step + labels.length) % labels.length
      if (labels[at].trim().toLocaleLowerCase().startsWith(letter)) return at
    }
  }
  return null
}

// The room to keep clear: the header's side padding, which is the gutter
// or the safe area beside a notch, and under the list the panel's own
// bottom margin, which the style sheet sets to the foot space (it moves
// nothing, since the panel is fixed and nothing follows it).
const marginsOf = panel => {
  const bar = document.querySelector(".app-bar")
  const side = bar ? getComputedStyle(bar) : null
  const px = value => {
    const n = parseFloat(value)
    return Number.isFinite(n) ? n : 8
  }
  return {
    left: px(side?.paddingLeft),
    right: px(side?.paddingRight),
    bottom: px(getComputedStyle(panel).marginBottom),
  }
}

// The visible part of the window, in the coordinates fixed boxes use.
const viewOf = () => {
  const root = document.documentElement
  const visual = window.visualViewport
  return {
    width: root.clientWidth,
    bottom: visual ? visual.offsetTop + visual.height : window.innerHeight,
  }
}

export const TopicPicker = {
  mounted() {
    this.button = () => document.getElementById(this.el.dataset.anchor)
    this.open = () => !this.el.classList.contains("hidden")
    this.options = () => Array.from(this.el.querySelectorAll('[role="option"]'))

    this.place = () => {
      const button = this.button()
      if (!button) return
      const root = document.documentElement
      const rem = parseFloat(getComputedStyle(root).fontSize) || 16
      const view = viewOf()
      const margins = marginsOf(this.el)
      // Hidden, the panel has no width yet: the style sheet's is
      // min(20rem, the window less the gutters).
      const panelWidth =
        this.el.offsetWidth || Math.min(20 * rem, view.width - margins.left - margins.right)
      const {top, left, maxHeight} = placement({
        button: button.getBoundingClientRect(),
        bar: button.closest("header")?.getBoundingClientRect(),
        view,
        panelWidth,
        margins,
        maxHeight: 28 * rem,
      })
      // On the panel itself, and only what has changed: a custom property
      // on <html> is handed down to every element of the page, and this
      // runs for each scroll while the list is open.
      const style = this.el.style
      for (const [name, px] of [["--topics-top", top], ["--topics-left", left], ["--topics-max-height", maxHeight]]) {
        if (style.getPropertyValue(name) !== `${px}px`) style.setProperty(name, `${px}px`)
      }
    }
    // LiveView leaves the panel's style as the hook left it.
    this.js().ignoreAttributes(this.el, ["style"])

    this.reflow = event => {
      if (!this.open()) return
      if (event?.type === "scroll" && this.el.contains(event.target)) return
      this.place()
    }

    this.close = (focus) => {
      if (!this.open()) return
      this.js().addClass(this.el, "hidden")
      this.js().removeClass(this.el, "flex")
      const button = this.button()
      if (button) {
        this.js().setAttribute(button, "aria-expanded", "false")
        if (focus) button.focus({preventScroll: true})
      }
    }

    // LiveView changes the classes in the next animation frame, so the
    // list is looked at after it.
    this.el.addEventListener("joseph:topics-toggled", () => {
      // Placed at once, so that it opens where it belongs, and again once
      // it is shown and has its width.
      this.place()
      requestAnimationFrame(() => requestAnimationFrame(() => {
        if (!this.open()) return
        this.place()
        const options = this.options()
        const chosen = options.find(o => o.getAttribute("aria-selected") === "true") ?? options[0]
        chosen?.focus({preventScroll: true})
      }))
    })

    this.el.addEventListener("keydown", event => {
      if (event.key === "Escape") {
        event.preventDefault()
        this.close(true)
        return
      }
      if (event.ctrlKey || event.metaKey || event.altKey) return
      const options = this.options()
      const index = options.indexOf(document.activeElement)
      const to = target(event.key, index, options.map(o => o.textContent))
      if (to === null) return
      event.preventDefault()
      options[to].focus()
    })

    this.outside = event => {
      if (!this.open()) return
      const button = this.button()
      if (this.el.contains(event.target) || button?.contains(event.target)) return
      this.close(false)
    }
    document.addEventListener("click", this.outside, true)
    this.unfollow = followOpen(this.el, "class", this.open, () => this.close(true))
    window.addEventListener("resize", this.reflow)
    document.addEventListener("scroll", this.reflow, {capture: true, passive: true})
    window.visualViewport?.addEventListener("resize", this.reflow)
    window.visualViewport?.addEventListener("scroll", this.reflow)
  },

  destroyed() {
    this.unfollow?.()
    document.removeEventListener("click", this.outside, true)
    window.removeEventListener("resize", this.reflow)
    document.removeEventListener("scroll", this.reflow, {capture: true})
    window.visualViewport?.removeEventListener("resize", this.reflow)
    window.visualViewport?.removeEventListener("scroll", this.reflow)
  },
}
