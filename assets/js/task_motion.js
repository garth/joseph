// The task list's motion. When a live update adds a task or a group
// heading, it grows in; when one leaves, a copy of it shrinks away where it
// was. A task that moves to another group (cards carry `data-group`) does
// both: a copy shrinks at its old place and the card itself grows in at the
// new one. The mechanics are `ListMotion`'s (list_motion.js), which the
// conversation shares.
//
// A list with `data-keep-focus` never leaves the keyboard on nothing: when
// the item that has the focus goes, its neighbour takes it, and the
// attribute names what does when the list is empty (keep_focus.js). The
// "Needs you" group has it. It also has `data-guard-taps`, which keeps a
// tap from answering a question that has just moved (tap_guard.js).
//
// The server sets `data-motion="on"` on the list for a live change or a
// group opened or closed, and `off` for the first load, a change of page or
// a search, which redraw the whole list.

import {keepFocus} from "./keep_focus.js"
import {ListMotion} from "./list_motion.js"
import {TapGuard} from "./tap_guard.js"

export {planMotion, frames, ENTER_MS, LEAVE_MS} from "./list_motion.js"

export const TaskMotion = {
  mounted() {
    this.motion = new ListMotion(this.el, {name: "task", heir: keepFocus(this.el)})
    this.guard = "guardTaps" in this.el.dataset ? new TapGuard(this.el) : null
  },

  destroyed() {
    this.motion.destroy()
    this.guard?.destroy()
  },

  updated() {
    this.motion.update()
    this.guard?.update()
  },
}
