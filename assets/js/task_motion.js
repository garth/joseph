// The task list's motion. When a live update adds a task or a group
// heading, it grows in; when one leaves, a copy of it shrinks away where it
// was, so the items below slide up rather than jump. A task that moves to
// another group does both: a copy shrinks at its old place and the card
// itself grows in at the new one.
//
// The list is a LiveView stream, and LiveView takes a removed item out of
// the page at once. So the hook keeps the list as it last saw it, and after
// each patch compares: what is new grows in, and what has gone comes back
// as a ghost, a copy with no ids that is inert and hidden from screen
// readers, which shrinks and is then removed. The cards themselves never
// wait on an animation, so nothing a test or a screen reader sees is held
// back.
//
// The server says when to move: `data-motion="on"` on the list for a live
// change or a group opened or closed, never for the first load, a change of
// page or a search, which redraw the whole list. Reduced motion, or a list
// that is not shown (the phone's panel while closed), moves nothing.
//
// A card that LiveView moves is taken out and put back, which drops the
// focus. The hook gives it back to the element that had it, when that is
// still in the list and nothing else has taken it.

export const ENTER_MS = 240
export const LEAVE_MS = 220
const ENTER_EASING = "cubic-bezier(0.2, 0, 0, 1)"
const LEAVE_EASING = "cubic-bezier(0.4, 0, 0.2, 1)"

// What changed between two readings of the list, each a list of
// `{id, group}` in order. `enter` holds the ids that grow in (new, or moved
// to another group), and `leave` the items that shrink away where they
// were, each with the id it goes before or after (`before`, `after`), taken
// from its old neighbours that stay where they were. With neither, it goes
// at the end.
export function planMotion(before, after) {
  const was = new Map(before.map((item) => [item.id, item]))
  const now = new Map(after.map((item) => [item.id, item]))
  const moved = (id) => {
    const a = was.get(id)
    const b = now.get(id)
    return a && b && a.group != null && b.group != null && a.group !== b.group
  }

  const enter = after.filter((item) => !was.has(item.id) || moved(item.id)).map((item) => item.id)
  const stays = (id) => now.has(id) && !moved(id)

  const leave = []
  before.forEach((item, index) => {
    if (stays(item.id)) return
    const next = before.slice(index + 1).find((other) => stays(other.id))
    const previous = before
      .slice(0, index)
      .reverse()
      .find((other) => stays(other.id))
    leave.push({
      id: item.id,
      before: next ? next.id : null,
      after: next || !previous ? null : previous.id,
    })
  })

  return {enter, leave}
}

// The keyframes for an item that grows in or shrinks away. The item keeps
// its own layout throughout: a negative bottom margin takes back the room
// it holds while a clip from the bottom hides what does not fit, so its
// text never squeezes or wraps afresh and the next item never overlaps it.
export function frames(height, margin) {
  const open = {marginBottom: `${margin}px`, clipPath: "inset(0 0 0 0)", opacity: 1}
  const shut = {marginBottom: `${-height}px`, clipPath: "inset(0 0 100% 0)", opacity: 0}
  return {enter: [shut, open], leave: [open, shut]}
}

const reduced = () =>
  typeof window.matchMedia === "function" &&
  window.matchMedia("(prefers-reduced-motion: reduce)").matches

export const TaskMotion = {
  mounted() {
    this.seen = this.read()
    this.ghostCount = 0
    this.focused = null

    this.onFocusIn = (event) => {
      this.focused = event.target
    }
    // A focus that went to another element, or that the reader took away
    // from a card still in the list, is not to be given back. One that went
    // because LiveView took its card out comes back in `updated`, before
    // this check runs.
    this.onFocusOut = (event) => {
      const left = event.target
      if (event.relatedTarget) {
        if (!this.el.contains(event.relatedTarget)) this.focused = null
        return
      }
      setTimeout(() => {
        if (this.focused === left && left.isConnected && document.activeElement !== left) {
          this.focused = null
        }
      }, 0)
    }
    this.el.addEventListener("focusin", this.onFocusIn)
    this.el.addEventListener("focusout", this.onFocusOut)
  },

  destroyed() {
    this.el.removeEventListener("focusin", this.onFocusIn)
    this.el.removeEventListener("focusout", this.onFocusOut)
  },

  updated() {
    const before = this.seen
    const now = this.read()
    this.seen = now
    this.refocus()

    const ghosts = Array.from(this.el.querySelectorAll(":scope > [data-ghost]"))

    // A patch that changes nothing in the list still takes every item out
    // and puts it back at the end, which leaves a ghost at the top: it goes
    // back to its place. A ghost from an earlier change would now stand
    // among the wrong neighbours, so it goes at once.
    if (!changed(before, now)) {
      ghosts.forEach((ghost) => this.put(ghost, ghost.motionPlace))
      return
    }
    ghosts.forEach((ghost) => ghost.remove())

    if (this.el.dataset.motion !== "on" || reduced()) return
    if (this.el.getClientRects().length === 0) return
    if (typeof this.el.animate !== "function") return

    const {enter, leave} = planMotion(before, now)
    const nodes = new Map(before.map((item) => [item.id, item.node]))

    // Every ghost goes in first and every size is read after, so the page
    // is laid out once.
    const leaving = leave.map((item) => this.placeGhost(nodes.get(item.id), item))
    const growing = enter.map((id) => document.getElementById(id)).filter(Boolean)
    const measure = (el) => [el, el.offsetHeight, parseFloat(getComputedStyle(el).marginBottom) || 0]
    const toLeave = leaving.map(measure)
    const toEnter = growing.map(measure)

    for (const [ghost, height, margin] of toLeave) {
      const run = ghost.animate(frames(height, margin).leave, {
        id: "task-leave",
        duration: LEAVE_MS,
        easing: LEAVE_EASING,
        fill: "forwards",
      })
      const done = () => ghost.remove()
      run.onfinish = done
      run.oncancel = done
    }
    for (const [el, height, margin] of toEnter) {
      el.animate(frames(height, margin).enter, {id: "task-enter", duration: ENTER_MS, easing: ENTER_EASING})
    }
  },

  // The items of the list as they stand, ghosts and the empty line
  // (`data-motion-skip`) left out.
  read() {
    return Array.from(this.el.children)
      .filter((el) => el.id && !el.hasAttribute("data-ghost") && !el.hasAttribute("data-motion-skip"))
      .map((el) => ({id: el.id, group: el.dataset.group ?? null, node: el}))
  },

  // A copy of an item that left, put where it was. LiveView leaves alone
  // an element with an id inside a stream and without the stream's mark,
  // so the ghost stays until its animation removes it.
  placeGhost(node, place) {
    const ghost = node.cloneNode(true)
    ghost.querySelectorAll("[id]").forEach((el) => el.removeAttribute("id"))
    ghost.removeAttribute("data-phx-stream")
    ghost.id = `tasks-ghost-${++this.ghostCount}`
    ghost.dataset.ghost = ""
    ghost.setAttribute("aria-hidden", "true")
    ghost.inert = true
    ghost.motionPlace = place
    this.put(ghost, place)
    return ghost
  },

  // Puts a ghost before the item that followed it, or after the one before
  // it, or at the end, keeping ghosts that share a place in the order they
  // were put there. One already in its place stays, so its animation runs
  // on undisturbed.
  put(ghost, {before, after}) {
    const ghostly = (el) => el !== null && el.hasAttribute("data-ghost")
    const placed = ghost.parentNode === this.el

    const next = before && document.getElementById(before)
    if (next && next.parentNode === this.el) {
      let el = placed ? ghost.nextElementSibling : null
      while (ghostly(el)) el = el.nextElementSibling
      if (el !== next) this.el.insertBefore(ghost, next)
      return
    }

    const previous = after && document.getElementById(after)
    if (previous && previous.parentNode === this.el) {
      let last = previous
      for (let el = previous.nextElementSibling; ghostly(el); el = el.nextElementSibling) {
        if (el === ghost) return
        last = el
      }
      last.after(ghost)
      return
    }

    let el = placed ? ghost.nextElementSibling : null
    while (ghostly(el)) el = el.nextElementSibling
    if (!placed || el !== null) this.el.appendChild(ghost)
  },

  refocus() {
    const el = this.focused
    const active = document.activeElement
    if (!el || active === el || !el.isConnected || !this.el.contains(el)) return
    if (active && active !== document.body) return
    if (el.closest("[inert]")) return
    el.focus({preventScroll: true})
  },
}

function changed(before, now) {
  if (before.length !== now.length) return true
  return before.some((item, i) => item.id !== now[i].id || item.group !== now[i].group)
}
