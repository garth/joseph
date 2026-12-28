// Keeps a tap in the "Needs you" list from answering the wrong question.
//
// When a row leaves the list, the rows under it move up, and when one
// comes they move down. A finger already on its way to a button then lands
// on another question's. So for a second after the rows have changed on
// this page, a tap on a button that sends something is held back, and the
// toast says so, for a reader who meant it to tap again. It makes no
// difference why the rows changed, or how long the news of it took to
// arrive: the second begins when this page moves.
//
// An answer by keyboard goes to the button that has the focus, wherever
// that is on the screen, so it is always sent. So is one just after the
// reader has folded or unfolded a group: those rows moved because the
// reader asked them to.

import {showToast} from "./toast.js"

export const HOLD_MS = 1000
export const IGNORED = "The list moved just before that tap, so nothing was sent. Tap again to send."

// The buttons of a question, and what sends anything else from a row.
const ANSWER = "[phx-click='react'], [data-need-send]"

// What stands where: the ids of the rows, and of the lines in the one that
// several pull requests share, in order.
const places = list =>
  Array.from(list.querySelectorAll(":scope > [id]:not([data-ghost]), li[id]"), el => el.id).join(" ")

// Which groups are unfolded, by the id of the button that folds them.
const groups = list =>
  new Map(
    Array.from(list.querySelectorAll(":scope > h3 > button[aria-expanded]"), el => [
      el.id,
      el.getAttribute("aria-expanded"),
    ]),
  )

export class TapGuard {
  constructor(list, say = showToast) {
    this.list = list
    this.say = say
    this.movedAt = -Infinity
    this.places = places(list)
    this.groups = groups(list)

    // LiveView listens on the window, so a click stopped here, on its way
    // down, never reaches it. The browser gives a click made with a key no
    // `detail`.
    this.onClick = event => {
      if (event.detail === 0 || !event.target.closest(ANSWER)) return
      if (event.timeStamp - this.movedAt >= HOLD_MS) return
      event.preventDefault()
      event.stopPropagation()
      this.say(IGNORED)
    }
    list.addEventListener("click", this.onClick, true)
  }

  destroy() {
    this.list.removeEventListener("click", this.onClick, true)
  }

  // Called after each patch.
  update() {
    const [were, folded] = [this.places, this.groups]
    this.places = places(this.list)
    this.groups = groups(this.list)
    if (this.places === were) return
    const asked = [...this.groups].some(([id, open]) => folded.has(id) && folded.get(id) !== open)
    if (!asked) this.movedAt = performance.now()
  }
}
