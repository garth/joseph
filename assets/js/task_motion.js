// The task list's motion. When a live update adds a task or a group
// heading, it grows in; when one leaves, a copy of it shrinks away where it
// was. A task that moves to another group (cards carry `data-group`) does
// both: a copy shrinks at its old place and the card itself grows in at the
// new one. The mechanics are `ListMotion`'s (list_motion.js), which the
// conversation shares.
//
// The server sets `data-motion="on"` on the list for a live change or a
// group opened or closed, and `off` for the first load, a change of page or
// a search, which redraw the whole list.

import {ListMotion} from "./list_motion.js"

export {planMotion, frames, ENTER_MS, LEAVE_MS} from "./list_motion.js"

export const TaskMotion = {
  mounted() {
    this.motion = new ListMotion(this.el, {name: "task"})
  },

  destroyed() {
    this.motion.destroy()
  },

  updated() {
    this.motion.update()
  },
}
