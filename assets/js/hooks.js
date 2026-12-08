// Small hooks for the dashboard and session pages.

// Keeps a scrolling list at its end as items arrive, unless the reader
// has scrolled back to look at something.
export const ScrollBottom = {
  mounted() {
    this.atEnd = true
    this.el.addEventListener("scroll", () => {
      this.atEnd = this.el.scrollHeight - this.el.scrollTop - this.el.clientHeight < 40
    })
    this.toEnd()
  },
  updated() {
    if (this.atEnd) this.toEnd()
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
