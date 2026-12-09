// Tells the server whether the user is using this page, so that no
// notification is pushed to any device while they are.
//
// The server counts a page as in use while it is connected, on screen and
// was touched within its idle window (two minutes by default). This hook
// reports the page's visibility and how long ago it was last touched: when
// the page connects, when it is shown or hidden, when it goes away, and
// while the user is busy with it, at most once every HEARTBEAT
// milliseconds. Between reports the server ages the last one itself, so a
// page that vanishes without a word stops counting once its window runs
// out.
//
// Scrolling is left out on purpose: the conversation scrolls itself as
// messages arrive. A scroll the user makes comes with a wheel, a touch or
// a key, and those count. A page coming into view counts as a touch,
// since someone has unlocked the phone or switched to the tab.

const HEARTBEAT = 25_000
const INTERACTIONS = ["pointerdown", "pointermove", "keydown", "wheel", "touchstart", "touchmove"]

// Kept outside the hook, so that it outlives a move to another page of the
// app, which mounts the hook again.
let lastTouched = null

// Whether a touch now should be reported. A page the server does not
// count as in use reports at once; one it does, only once the heartbeat
// has passed.
export const shouldReport = ({now, lastSentAt, reportedActive, interval = HEARTBEAT}) =>
  !reportedActive || lastSentAt === null || now - lastSentAt >= interval

const visible = () => document.visibilityState === "visible"

export const Activity = {
  mounted() {
    this.lastSentAt = null
    this.reportedActive = false

    this.report = (shown = visible()) => {
      const now = Date.now()
      const idle = lastTouched === null ? null : Math.max(0, now - lastTouched)
      try {
        this.pushEvent("activity", {visible: shown, idle_ms: idle})
      } catch (_error) {
        // Not connected: the server has dropped the page already.
      }
      this.lastSentAt = now
      this.reportedActive = shown && idle !== null
    }

    this.touched = () => {
      lastTouched = Date.now()
      if (!visible()) return
      const report = shouldReport({
        now: lastTouched,
        lastSentAt: this.lastSentAt,
        reportedActive: this.reportedActive,
      })
      if (report) this.report()
    }

    this.shownOrHidden = () => {
      if (visible()) lastTouched = Date.now()
      this.report()
    }

    this.gone = () => this.report(false)

    for (const type of INTERACTIONS) {
      window.addEventListener(type, this.touched, {capture: true, passive: true})
    }
    document.addEventListener("visibilitychange", this.shownOrHidden)
    window.addEventListener("pagehide", this.gone)
    this.report()
  },
  reconnected() {
    this.report()
  },
  destroyed() {
    for (const type of INTERACTIONS) {
      window.removeEventListener(type, this.touched, {capture: true})
    }
    document.removeEventListener("visibilitychange", this.shownOrHidden)
    window.removeEventListener("pagehide", this.gone)
  },
}
