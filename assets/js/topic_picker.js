// The topic picker (JosephWeb.DashboardLive): the list of the
// conversation's topics that the button beside the Joseph icon opens.
// The button's JS commands open and close it, and LiveView keeps what
// they did across redraws. This hook does the rest in the browser:
//
// - places the list under the button on a wide screen (on a phone the
//   style sheet makes it a sheet from the bottom and ignores the place),
//   through --topics-top and --topics-left on <html>, since LiveView takes
//   away a style it did not render;
// - moves the focus to the chosen option when the list opens;
// - arrow keys, Home and End move between the options, and a letter goes
//   to the next topic that begins with it;
// - Escape closes the list and gives the focus back to the button, and a
//   click outside the list and the button closes it.

// Where the list goes: `gap` pixels under the header bar, with its left
// edge at the button's and never closer than `gutter` to the window's
// edges. Rects are {bottom, left}; numbers are pixels.
export const placement = ({button, bar, width, panelWidth, gutter, gap = 8}) => ({
  top: Math.round((bar ?? button).bottom + gap),
  left: Math.round(Math.max(gutter, Math.min(button.left, width - panelWidth - gutter))),
})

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

const gutterOf = root => {
  const value = parseFloat(getComputedStyle(root).getPropertyValue("--app-gutter"))
  const rem = parseFloat(getComputedStyle(root).fontSize) || 16
  return Number.isFinite(value) ? value * rem : 8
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
      const {top, left} = placement({
        button: button.getBoundingClientRect(),
        bar: document.getElementById("app-bar")?.getBoundingClientRect(),
        width: root.clientWidth,
        panelWidth: this.el.offsetWidth || 288,
        gutter: gutterOf(root),
      })
      root.style.setProperty("--topics-top", `${top}px`)
      root.style.setProperty("--topics-left", `${left}px`)
    }

    this.close = (focus) => {
      if (!this.open()) return
      this.js().addClass(this.el, "hidden")
      this.js().removeClass(this.el, "flex")
      const scrim = document.getElementById("topic-picker-scrim")
      if (scrim) this.js().addClass(scrim, "hidden")
      const button = this.button()
      if (button) {
        this.js().setAttribute(button, "aria-expanded", "false")
        if (focus) button.focus({preventScroll: true})
      }
    }

    // LiveView changes the classes in the next animation frame, so the
    // list is looked at after it.
    this.el.addEventListener("joseph:topics-toggled", () => {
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
    window.addEventListener("resize", this.place)
  },

  destroyed() {
    document.removeEventListener("click", this.outside, true)
    window.removeEventListener("resize", this.place)
  },
}
