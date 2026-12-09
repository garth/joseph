// Small hooks for the dashboard and session pages.

// Keeps a scrolling list at its end as items arrive, unless the reader
// has scrolled back to look at something. It also stays at its end when
// the list itself changes height, as it does when an on-screen keyboard
// opens, so the newest item is not left behind the keyboard.
export const ScrollBottom = {
  mounted() {
    this.atEnd = true
    this.height = this.el.clientHeight
    this.el.addEventListener("scroll", () => {
      // A change of height moves the end and fires this too. That is not
      // the reader scrolling back, so it is left to the observer below.
      if (this.el.clientHeight !== this.height) return
      this.atEnd = this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight < 40
    })
    this.resized = new ResizeObserver(() => {
      this.height = this.el.clientHeight
      if (this.atEnd) this.toEnd()
    })
    this.resized.observe(this.el)
    this.toEnd()
  },
  updated() {
    if (this.atEnd) this.toEnd()
  },
  destroyed() {
    this.resized.disconnect()
  },
  toEnd() {
    this.el.scrollTop = this.el.scrollHeight
  },
}

// Shows a time in the reader's own time zone. The server renders UTC.
export const LocalTime = {
  mounted() {
    this.show()
  },
  updated() {
    this.show()
  },
  show() {
    const time = new Date(this.el.dateTime)
    if (isNaN(time)) return
    const today = new Date().toDateString() === time.toDateString()
    const clock = time.toLocaleTimeString([], {hour: "2-digit", minute: "2-digit"})
    const day = time.toLocaleDateString([], {day: "numeric", month: "short"})
    this.el.textContent = today ? clock : `${day} ${clock}`
    this.el.title = time.toLocaleString()
  },
}

// Tells the server whether this page is on screen, so that it need not
// send a notification about something the user is looking at.
export const Visibility = {
  mounted() {
    this.report = () => this.pushEvent("visibility", {visible: document.visibilityState === "visible"})
    document.addEventListener("visibilitychange", this.report)
    this.report()
  },
  reconnected() {
    this.report()
  },
  destroyed() {
    document.removeEventListener("visibilitychange", this.report)
  },
}

// A message box that takes several lines.
//
// With a keyboard, Enter sends and Shift+Enter starts a new line. On a
// touch screen the Return key starts a new line, because there is no Shift
// to hold there, and the send button sends. Ctrl+Enter and Cmd+Enter send
// on both.
//
// The box is one line tall when empty and grows with what is typed, up to
// data-max-lines lines, and scrolls inside itself beyond that. Its parent
// has phx-update="ignore", so a change from the server leaves the text, the
// cursor and the height alone. The server asks for the box to be cleared
// once it has taken the message.
const touch = window.matchMedia("(pointer: coarse)")

export const Composer = {
  mounted() {
    const form = this.el.form

    this.el.addEventListener("keydown", event => {
      // Enter that ends an input method's composition is not a send.
      if (event.key !== "Enter" || event.isComposing || event.keyCode === 229) return
      const chord = event.ctrlKey || event.metaKey
      if (!chord && (event.shiftKey || event.altKey || touch.matches)) return
      event.preventDefault()
      form.requestSubmit()
    })
    this.el.addEventListener("input", () => this.grow())

    // White space alone is not a message. This runs before LiveView hears
    // of the submit, so nothing is sent.
    this.submit = event => {
      if (this.el.value.trim() !== "") return
      event.preventDefault()
      event.stopImmediatePropagation()
    }
    form.addEventListener("submit", this.submit, true)

    // A press on the send button would take the focus from the box, and on
    // a phone that closes the keyboard between one message and the next.
    this.button = form.querySelector("[type=submit]")
    this.keepFocus = event => {
      if (document.activeElement === this.el) event.preventDefault()
    }
    if (this.button) this.button.addEventListener("mousedown", this.keepFocus)

    // The width decides where the lines wrap, so the height follows it.
    this.width = this.el.clientWidth
    this.resized = new ResizeObserver(() => {
      if (this.el.clientWidth === this.width) return
      this.width = this.el.clientWidth
      this.grow()
    })
    this.resized.observe(this.el)

    this.handleEvent("composer:clear", () => {
      this.el.value = ""
      this.grow()
    })
    this.grow()
  },
  destroyed() {
    this.resized.disconnect()
    if (this.el.form) this.el.form.removeEventListener("submit", this.submit, true)
    if (this.button) this.button.removeEventListener("mousedown", this.keepFocus)
  },
  grow() {
    const style = getComputedStyle(this.el)
    const lines = parseInt(this.el.dataset.maxLines, 10) || 6
    const padding = parseFloat(style.paddingTop) + parseFloat(style.paddingBottom)
    const limit = Math.ceil(parseFloat(style.lineHeight) * lines + padding)

    this.el.style.height = "auto"
    const wanted = this.el.scrollHeight
    this.el.style.height = `${Math.min(wanted, limit)}px`
    this.el.style.overflowY = wanted > limit ? "auto" : "hidden"
  },
}
