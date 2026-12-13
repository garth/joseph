// A tabs node on a widget's card (JosephWeb.WidgetComponents): a row of
// tabs over two to four views of the card. The server draws every view,
// with the spec's default shown and the rest hidden, so switching needs no
// round trip: this hook shows one view and hides the others.
//
// The choice is kept in local storage, so each device remembers it for
// each widget and each tabs node (data-store names the key). It is kept
// by the tab's label, which the spec keeps unique, so a tab moved to
// another place keeps its choice and one taken out falls back to the
// default.
//
// When the card's data changes, LiveView patches the card and puts back
// the attributes the server drew, which show the default tab. LiveView
// calls updated() straight after, before the browser paints, and the hook
// shows the chosen tab again.
//
// Keys follow the WAI-ARIA tabs pattern, with the view following the
// focus: Left and Right (wrapping round), Home and End.

// The index of the tab to show: the one with the stored label, or else the
// default, or else the first.
export const chosenIndex = (labels, stored, fallback) => {
  const found = stored == null ? -1 : labels.indexOf(stored)
  if (found >= 0) return found
  const n = Number(fallback)
  return Number.isInteger(n) && n >= 0 && n < labels.length ? n : 0
}

// The tab a key moves to from `index` among `count`, or null for a key the
// tabs do not take.
export const keyTarget = (key, index, count) => {
  switch (key) {
    case "ArrowRight":
      return (index + 1) % count
    case "ArrowLeft":
      return (index - 1 + count) % count
    case "Home":
      return 0
    case "End":
      return count - 1
    default:
      return null
  }
}

const read = key => {
  try {
    return key ? window.localStorage.getItem(key) : null
  } catch (_error) {
    return null
  }
}

const write = (key, value) => {
  try {
    if (key) window.localStorage.setItem(key, value)
  } catch (_error) {
    // Private browsing or a full store: the choice lasts until the card
    // is drawn afresh.
  }
}

export const WidgetTabs = {
  mounted() {
    this.label = read(this.el.dataset.store)
    this.onClick = event => {
      const tab = event.target.closest("[role=tab]")
      if (!tab || !this.tabs().includes(tab)) return
      this.choose(this.tabs().indexOf(tab), false)
    }
    this.onKey = event => {
      const tabs = this.tabs()
      const index = tabs.indexOf(event.target)
      if (index < 0 || event.altKey || event.ctrlKey || event.metaKey) return
      const to = keyTarget(event.key, index, tabs.length)
      if (to === null) return
      event.preventDefault()
      this.choose(to, true)
    }
    this.el.addEventListener("click", this.onClick)
    this.el.addEventListener("keydown", this.onKey)
    this.show()
  },

  updated() {
    this.show()
  },

  destroyed() {
    this.el.removeEventListener("click", this.onClick)
    this.el.removeEventListener("keydown", this.onKey)
  },

  // The node's own tabs and views, not those of a tabs node inside one.
  tabs() {
    const list = this.el.querySelector(":scope > [role=tablist]")
    return list ? Array.from(list.querySelectorAll(":scope > [role=tab]")) : []
  },

  panels() {
    return Array.from(this.el.querySelectorAll(":scope > [role=tabpanel]"))
  },

  choose(index, focus) {
    const tab = this.tabs()[index]
    if (!tab) return
    this.label = tab.dataset.label
    write(this.el.dataset.store, this.label)
    this.show()
    if (focus) tab.focus()
  },

  show() {
    const tabs = this.tabs()
    if (tabs.length === 0) return
    const index = chosenIndex(
      tabs.map(tab => tab.dataset.label),
      this.label,
      this.el.dataset.default,
    )
    tabs.forEach((tab, i) => {
      tab.setAttribute("aria-selected", i === index ? "true" : "false")
      tab.tabIndex = i === index ? 0 : -1
    })
    this.panels().forEach((panel, i) => {
      panel.hidden = i !== index
    })
  },
}
