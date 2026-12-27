// The card of a permission request (JosephComponents.permission/1): its
// full-screen view, and the line that says how much of it is still below.
//
// The card is a <dialog>. While it is closed the style sheet shows it in
// the page, and showModal() makes the same element fill the screen, so
// there is one copy of the command and one pair of answer buttons. The
// full view is closed by its button, by Escape, by a click beside it, by a
// phone's back gesture and by the Android app's Back button (viewers.js).
// The focus goes to the request when it opens and back to the button that
// opened it when it closes.
//
// Neither opening nor closing answers the request. Something else is under
// the finger once the card has changed its size, and that may be Allow, so
// for a moment after each change the answer buttons take no press: the
// second tap of a double tap answers nothing.
//
// The server can take the card away at any time, when the request is
// answered elsewhere or expires. The full view goes with it.
import {layer} from "./viewers.js"
import {nextStop} from "./markdown_viewer.js"

// How long the answer buttons take no press after the card changed, in
// milliseconds: longer than a double tap or a double click.
export const SETTLE_MS = 500

const FOCUSABLE = "a[href], button:not([disabled]), [tabindex='0']"
const ANSWER = "[data-permission-answer]"

// The first of `count` lines that ends below `edge`, where bottom(i) gives
// the lower edge of line i; `count` when none does. The lines are in
// order, so this halves the rest each time and a long file costs little.
export function firstBelow(count, bottom, edge) {
  let low = 0
  let high = count
  while (low < high) {
    const middle = (low + high) >> 1
    if (bottom(middle) > edge) high = middle
    else low = middle + 1
  }
  return low
}

// What the line under the request says, or null when all of it is in view
// without scrolling. `lines` is how many lines end below the visible part.
export function moreText({scrolls, atEnd, lines}) {
  if (!scrolls) return null
  if (atEnd) return "End of the request"
  if (lines < 1) return "↓ More below"
  return lines === 1 ? "↓ 1 more line below" : `↓ ${lines} more lines below`
}

export const PermissionCard = {
  mounted() {
    const dialog = this.el
    const slot = dialog.parentElement
    const part = name => dialog.querySelector(`[data-permission-${name}]`)
    const expand = part("expand")
    const scroll = part("scroll")

    // LiveView would take away what the server did not render.
    this.js().ignoreAttributes(dialog, ["open"])
    this.js().ignoreAttributes(slot, ["style"])

    // A browser without modal dialogs still has the whole request, which
    // scrolls in the card.
    if (typeof dialog.showModal !== "function") expand.hidden = true

    this.measure = () => {
      const more = part("more")
      const edge = scroll.getBoundingClientRect().bottom
      const lines = scroll.querySelectorAll(".exact-line")
      const text = moreText({
        scrolls: scroll.scrollHeight > scroll.clientHeight + 1,
        atEnd: scroll.scrollTop + scroll.clientHeight >= scroll.scrollHeight - 2,
        lines: lines.length - firstBelow(lines.length, i => lines[i].getBoundingClientRect().bottom, edge + 1),
      })
      more.hidden = text === null
      if (text !== null && more.textContent !== text) more.textContent = text
      more.toggleAttribute("data-end", text === "End of the request")
    }
    scroll.addEventListener("scroll", this.measure, {passive: true})
    if (typeof ResizeObserver === "function") {
      this.sizes = new ResizeObserver(() => this.measure())
      this.sizes.observe(scroll)
      if (scroll.firstElementChild) this.sizes.observe(scroll.firstElementChild)
    }
    this.measure()

    // The time until which the answer buttons take no press.
    let settled = 0
    const settle = () => (settled = performance.now() + SETTLE_MS)
    this.guard = event => {
      if (performance.now() >= settled) return
      if (!event.target.closest || !event.target.closest(ANSWER)) return
      event.preventDefault()
      event.stopPropagation()
    }
    window.addEventListener("click", this.guard, true)

    const open = () => {
      if (dialog.open) return
      settle()
      // The card leaves its place in the page, which would close up and
      // move everything under it.
      slot.style.height = `${slot.getBoundingClientRect().height}px`
      const at = scroll.scrollTop
      dialog.showModal()
      this.release = layer(close)
      scroll.scrollTop = at
      scroll.focus({preventScroll: true})
      this.measure()
    }

    const closed = () => {
      if (!this.release) return
      settle()
      this.release()
      this.release = null
      slot.style.height = ""
      this.measure()
      if (expand.isConnected) expand.focus({preventScroll: true})
    }
    const close = () => {
      const at = scroll.scrollTop
      if (dialog.open) dialog.close()
      scroll.scrollTop = at
      closed()
    }

    dialog.addEventListener("click", event => {
      if (event.target.closest("[data-permission-expand]")) return open()
      if (!dialog.open) return
      if (event.target.closest("[data-permission-collapse]")) return close()
      // The answer goes to the server first. What comes of it, an error
      // included, is said on the page, which the full view would cover.
      if (event.target.closest(ANSWER)) return void setTimeout(close, 0)
      if (event.target !== dialog) return
      // A click on the dimmed page beside the card lands on the dialog
      // itself, outside its box.
      const box = dialog.getBoundingClientRect()
      const inside =
        event.clientX >= box.left && event.clientX <= box.right &&
        event.clientY >= box.top && event.clientY <= box.bottom
      if (!inside) close()
    })

    // In the capture phase, so that Escape closes this and nothing under it.
    this.keys = event => {
      // A key held down presses a button again and again, which would open
      // and close the view for as long as it is held.
      const toggle = event.target.closest?.("[data-permission-expand], [data-permission-collapse]")
      if (event.repeat && event.key === "Enter" && toggle && dialog.contains(toggle)) {
        event.preventDefault()
        return
      }
      if (event.defaultPrevented || !dialog.open) return
      if (event.key === "Escape") {
        event.preventDefault()
        event.stopPropagation()
        close()
      } else if (event.key === "Tab") {
        const stops = [...dialog.querySelectorAll(FOCUSABLE)].filter(
          element => element.getClientRects().length > 0,
        )
        const active = dialog.contains(document.activeElement) ? document.activeElement : null
        const next = nextStop(stops, active, event.shiftKey)
        if (!next) return
        event.preventDefault()
        next.focus()
      }
    }
    window.addEventListener("keydown", this.keys, true)

    // The browser closes a dialog itself at times, as a phone's back
    // gesture may, and says so a moment after.
    dialog.addEventListener("close", () => {
      if (!dialog.open) closed()
    })

    // Whether the focus was last in this card, so that it is not lost with
    // the card when the request is settled.
    this.focusMoved = event => (this.focused = dialog.contains(event.target))
    document.addEventListener("focusin", this.focusMoved)
  },

  updated() {
    this.measure()
  },

  destroyed() {
    window.removeEventListener("click", this.guard, true)
    window.removeEventListener("keydown", this.keys, true)
    document.removeEventListener("focusin", this.focusMoved)
    this.sizes?.disconnect()
    this.release?.()
    this.release = null

    const active = document.activeElement
    if (!this.focused || (active && active !== document.body)) return
    // To the next request, or to the conversation or log it came from.
    const next = document.querySelector("[data-permission-expand]:not([hidden]), #messages, #events")
    next?.focus({preventScroll: true})
  },
}
