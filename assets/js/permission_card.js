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
// the finger once a card has changed its size, or has come or gone, and that
// may be Allow, of this request or of another. So for a moment after each
// change, and after an answer, no card's answer buttons take a press: the
// second tap of a double tap answers nothing. The buttons are drawn as
// disabled for that moment. A key held down presses a button once.
//
// The server can take the card away at any time, when the request is
// answered elsewhere or expires. The full view goes with it.
import {layer} from "./viewers.js"
import {nextStop} from "./markdown_viewer.js"

// How long the answer buttons take no press after a card changed, in
// milliseconds: longer than a double tap or a double click.
export const SETTLE_MS = 500

const FOCUSABLE = "a[href], button:not([disabled]), [tabindex='0']"
const ANSWER = "[data-permission-answer]"
const BUTTON = `[data-permission-expand], [data-permission-collapse], ${ANSWER}`

// The time until which no answer button takes a press. One for all cards,
// since a tap meant for one can land on another.
let settled = 0
const settle = () => {
  settled = performance.now() + SETTLE_MS
  showSettling()
}

// The buttons look disabled until then. They are not `disabled`, which would
// take the focus from them. The guard goes by the time alone, so a button
// takes a press once it is over even if this is late.
let settling
const showSettling = () => {
  const left = settled - performance.now()
  for (const button of document.querySelectorAll(ANSWER)) {
    if (left > 0) button.setAttribute("aria-disabled", "true")
    else button.removeAttribute("aria-disabled")
  }
  clearTimeout(settling)
  if (left > 0) settling = setTimeout(showSettling, Math.ceil(left))
}

const guard = event => {
  if (!event.target.closest?.(ANSWER)) return
  if (performance.now() >= settled) return void settle()
  event.preventDefault()
  event.stopPropagation()
}
const heldKey = event => {
  if (event.repeat && event.key === "Enter" && event.target.closest?.(BUTTON)) {
    event.preventDefault()
    event.stopPropagation()
  }
}

// The listeners are there while there is a card.
let cards = 0
const watch = () => {
  if (cards++ > 0) return
  window.addEventListener("click", guard, true)
  window.addEventListener("keydown", heldKey, true)
}
const unwatch = () => {
  if (--cards > 0) return
  window.removeEventListener("click", guard, true)
  window.removeEventListener("keydown", heldKey, true)
}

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
// A long request is on the page a part at a time: `part` of `parts`.
export function moreText({scrolls, atEnd, lines, part = 1, parts = 1}) {
  const where = parts > 1 ? ` in part ${part} of ${parts}` : ""
  if (!scrolls || atEnd) {
    if (part < parts) return `End of part ${part} of ${parts}`
    return scrolls ? "End of the request" : null
  }
  if (lines < 1) return `↓ More below${where}`
  return (lines === 1 ? "↓ 1 more line below" : `↓ ${lines} more lines below`) + where
}

const visible = element => element.getClientRects().length > 0

export const PermissionCard = {
  mounted() {
    const dialog = this.el
    const slot = (this.slot = dialog.parentElement)
    const part = name => dialog.querySelector(`[data-permission-${name}]`)
    const expand = part("expand")
    const scroll = part("scroll")

    // LiveView would take away what the server did not render.
    this.js().ignoreAttributes(dialog, ["open"])
    this.js().ignoreAttributes(slot, ["style"])
    for (const button of dialog.querySelectorAll(ANSWER)) {
      this.js().ignoreAttributes(button, ["aria-disabled"])
    }

    // A browser without modal dialogs still has the whole request, which
    // scrolls in the card.
    if (typeof dialog.showModal !== "function") expand.hidden = true

    // Which part of a long request is drawn, and its lines, looked up once.
    let lines = null
    const shown = () => {
      const {permissionPart = 1, permissionParts = 1} =
        scroll.querySelector("[data-permission-parts]")?.dataset || {}
      return {part: Number(permissionPart), parts: Number(permissionParts)}
    }
    let now = shown()

    this.measure = () => {
      const more = part("more")
      const edge = scroll.getBoundingClientRect().bottom
      lines ||= scroll.querySelectorAll(".exact-line")
      const text = moreText({
        ...now,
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
    this.changes = new MutationObserver(() => {
      lines = null
      const {part, parts} = shown()
      if (part !== now.part) {
        // Another part starts at its top, and may move the buttons.
        settle()
        scroll.scrollTop = 0
      }
      now = {part, parts}
      this.measure()
    })
    this.changes.observe(scroll, {
      subtree: true, childList: true, attributes: true, attributeFilter: ["data-permission-part"],
    })
    this.measure()

    watch()
    settle()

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
      if (event.defaultPrevented || !dialog.open) return
      if (event.key === "Escape") {
        event.preventDefault()
        event.stopPropagation()
        close()
      } else if (event.key === "Tab") {
        const stops = [...dialog.querySelectorAll(FOCUSABLE)].filter(visible)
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
    settle()
    unwatch()
    this.changes.disconnect()
    window.removeEventListener("keydown", this.keys, true)
    document.removeEventListener("focusin", this.focusMoved)
    this.sizes?.disconnect()
    this.release?.()
    this.release = null
    // Set while the full view was open. LiveView may use the slot again.
    this.slot.style.height = ""

    const active = document.activeElement
    if (!this.focused || (active && active !== document.body)) return
    // To another request, or to the conversation or log it came from, which
    // may come before the requests on the page.
    const next =
      [...document.querySelectorAll("[data-permission-expand]")].find(visible) ||
      document.querySelector("#messages, #events")
    next?.focus({preventScroll: true})
  },
}
