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

// A message box: Enter sends, Shift+Enter starts a new line, and the box
// grows with what is typed. The server clears it once the message is sent.
export const Composer = {
  mounted() {
    this.el.addEventListener("keydown", event => {
      if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
        event.preventDefault()
        this.el.form.requestSubmit()
      }
    })
    this.el.addEventListener("input", () => this.grow())
    this.handleEvent("composer:clear", () => {
      this.el.value = ""
      this.grow()
    })
  },
  grow() {
    this.el.style.height = "auto"
    this.el.style.height = `${this.el.scrollHeight}px`
  },
}
