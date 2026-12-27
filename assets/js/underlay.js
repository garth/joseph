// Measures something that floats over a list, so the list can be padded
// by as much and scroll under it (the "scrolling under the glass" rules
// in app.css).
//
// The element names a custom property in data-underlay: --under-top for
// a stack over the head of a list (.under-top), --under-bottom for one
// over its end (.under-bottom, the message box and what floats with it).
// The hook keeps that property at the element's height in pixels, as the
// element grows and shrinks: the message box as lines are typed, the
// strip above the conversation when a filter is on. When the element
// goes, so does the property, and the style sheet's own value applies.
//
// The property is written on the elements that use it and on nothing
// above them: a stack's height on the list beside it (the .under-scroll
// of the same .under box), and anything else's (the requests for a
// decision, --permissions-space) on the elements its data-underlay-for
// selects. A custom property is inherited, so one written on <html>, or
// on the box, made the browser work out the style of every message again
// each time a size changed. app.css registers these as not inherited, so
// one written on the list stops at the list.
//
// LiveView takes away what it did not render when it next draws an
// element, so the hook has it leave the style of these elements alone
// (`ignoreAttributes`).
//
// A stack also has an edge: the bar nearest the open part of the list
// (the last one in an upper stack, the first in a lower one). The frost
// behind the stack takes that bar's rounded outline where it meets the
// open part, so the hook writes the bar's height and corner radius on the
// stack itself, as `<property>-edge` and `<property>-radius`.
//
// Something marked data-underlay-float (the "Working" line over the
// message box, and the countdown before the assistant gesture's words are
// sent) floats outside the stack, over the list. It is no part of
// the stack's height or its frost, but the list is padded for it as well,
// with the stack's gap, so the end of the last message is not left under
// it. That room is written apart, as `<property>-float`, because app.css
// slides the list's padding to it when the float comes or goes, and does
// not slide the stack's own height (the message box as lines are typed).
// A float marked data-shown="false" is there but hidden, fading out or
// away, and takes no room. The server says so for a float it draws, and
// the page for one LiveView leaves to it (phx-update="ignore").
//
// Two floats can show at once. One marked data-underlay-float="wide" is
// as wide as the stack, so whatever comes before it in the stack and
// would lie on it stands above it: the other floats, and anything marked
// data-underlay-lift (the button that goes to the latest message). The
// hook writes how far up on each of them, as --under-float-lift, and
// app.css slides them there. As the room changes it also marks the list
// and the stack with data-float-way, "in" when it grows and "out" when it
// shrinks, which picks the timing of the slide. A float that goes because
// a message has come in its place is marked data-gave-way: the room it
// gives back then slides with the timing of the message growing in, "in"
// as well, or the end of the list would rise and sink again.
//
// Every hook on the page is measured in one go and then written in one
// go: a write between two readings would make the browser lay the page
// out again for the second.

// The height to write for an element `height` pixels tall: whole pixels,
// rounded up so the list is never padded by less than the glass covers.
export const measured = height => `${Math.max(0, Math.ceil(height))}px`

// Which of a stack's parts is its edge bar: the one nearest the list's
// open part that takes up room. Parts are {height, float}; `side` is
// "top" for an upper stack and "bottom" for a lower one. -1 when no part
// takes up room.
export const edgeIndex = (parts, side) => {
  const order = parts.map((part, i) => [part, i])
  if (side === "top") order.reverse()
  const found = order.find(([part]) => !part.float && part.height > 0)
  return found ? found[1] : -1
}

// The room the list keeps for what floats beside a stack, from the
// floats' heights and the gap between each and the stack.
export const floatRoom = (floats, gap) =>
  floats.filter(h => h > 0).reduce((total, h) => total + h + gap, 0)

// How far up each part of a stack stands, given what it is: the room of
// the wide floats that show and come after it. Parts are {height, wide},
// from the top down.
export const lifts = (parts, gap) =>
  parts.map((_part, i) => floatRoom(parts.slice(i + 1).filter(part => part.wide).map(part => part.height), gap))

// Whether a part of a stack is a float that takes no room now.
const hiddenFloat = el => el.hasAttribute("data-underlay-float") && el.dataset.shown === "false"

// What the hook writes on elements LiveView draws, which LiveView is
// told to leave as the hook left it.
const SETTLING = "data-underlay-settling"
const WAY = "data-float-way"
const GAVE_WAY = "data-gave-way"
const KEPT = ["style", SETTLING, WAY]
const kept = new WeakSet()
const keep = (hook, el) => {
  if (kept.has(el)) return
  kept.add(el)
  // A hook that a test made by hand has no LiveView behind it.
  if (typeof hook.js !== "function") return
  // LiveView leaves the inside of an ignored element alone but not its
  // data attributes, so the page's own word on whether a float shows is
  // named too. A second call for an element would replace the first.
  const own = el.matches('[data-underlay-float][phx-update="ignore"]') ? ["data-shown", GAVE_WAY] : []
  hook.js().ignoreAttributes(el, [...KEPT, ...own])
}

// While a page's stacks are first measured, or measured afresh after a
// live navigation, the list's padding takes the room at once: it is not
// a change the reader saw. The mark on the lists and their lower stacks
// holds app.css's slide back for two frames, so the first style the list
// gets is the measured one. It is on those elements and not on <html>,
// where a class made the browser look at the whole page again.
let settling = 0
const settle = hook => {
  const token = ++settling
  const marked = [...document.querySelectorAll(".under-scroll, .under-bottom")]
  for (const el of marked) {
    keep(hook, el)
    el.setAttribute(SETTLING, "")
  }
  requestAnimationFrame(() =>
    requestAnimationFrame(() => {
      if (token !== settling) return
      for (const el of document.querySelectorAll(`[${SETTLING}]`)) el.removeAttribute(SETTLING)
    }),
  )
}

// Which hook last wrote each property of an element. On the way from one
// page to the next, the new page's element may be measured before the old
// one is told it has gone, and the old one must then leave alone what the
// two share.
const owners = new WeakMap()
const own = (hook, el, name) => {
  if (!owners.has(el)) owners.set(el, new Map())
  owners.get(el).set(name, hook)
}

// Tells the lists that the room at their ends has changed, so that one
// that is at its end can stay there (ScrollBottom in hooks.js). The
// padding changes no size an observer would see.
const changed = () => window.dispatchEvent(new CustomEvent("joseph:underlay"))

// One observer for every hook, so that stacks that change size in the
// same frame are measured together.
const hooks = new WeakMap()
const sizes =
  typeof ResizeObserver === "function"
    ? new ResizeObserver(entries => {
        for (const entry of entries) {
          const hook = hooks.get(entry.target)
          if (hook) schedule(hook)
        }
      })
    : null

// The hooks to measure, once whatever asked has finished: all of them are
// read first and written after.
const waiting = new Set()
let queued = false
const schedule = hook => {
  waiting.add(hook)
  if (queued) return
  queued = true
  queueMicrotask(flush)
}
const flush = () => {
  queued = false
  const now = [...waiting].filter(hook => hook.watching && hook.el.isConnected)
  waiting.clear()
  const read = now.map(hook => [hook, hook.read()])
  let room = false
  for (const [hook, found] of read) room = hook.write(found) || room
  if (room) changed()
}

export const Underlay = {
  mounted() {
    this.property = this.el.dataset.underlay
    if (!this.property) return
    this.stack = this.el.classList.contains("under-top") || this.el.classList.contains("under-bottom")
    this.side = this.el.classList.contains("under-top") ? "top" : "bottom"
    this.watching = true
    this.watched = new Set()
    this.written = new Map()
    settle(this)
    // A part that comes or goes may leave the stack's height as it was
    // (the floating line) and still change the edge or the room, and so
    // may a float that shows or hides.
    this.parts = new MutationObserver(() => {
      this.observe()
      schedule(this)
    })
    this.parts.observe(this.el, {childList: true, subtree: true, attributeFilter: ["data-shown"]})
    this.observe()
    schedule(this)
  },
  // The stack and what floats beside it: the stack's own height leaves
  // the floating parts out, so they are watched one by one.
  observe() {
    if (!sizes) return
    const floats = this.el.querySelectorAll(":scope > [data-underlay-float]")
    for (const el of floats) keep(this, el)
    const wanted = new Set([this.el, ...floats])
    for (const el of this.watched) {
      if (wanted.has(el)) continue
      sizes.unobserve(el)
      hooks.delete(el)
    }
    for (const el of wanted) {
      if (this.watched.has(el)) continue
      hooks.set(el, this)
      sizes.observe(el)
    }
    this.watched = wanted
  },
  // The elements that take the element's height: the list beside a
  // stack, or whatever data-underlay-for selects.
  targets() {
    if (this.el.dataset.underlayFor) return [...document.querySelectorAll(this.el.dataset.underlayFor)]
    const box = this.el.parentElement
    return box ? [...box.querySelectorAll(":scope > .under-scroll")] : []
  },
  // Everything the hook needs from the page, and no write.
  read() {
    const value = measured(this.el.getBoundingClientRect().height)
    if (!this.stack) return {value}
    const children = [...this.el.children]
    // A float's height is its layout box's, which its fade's transform
    // leaves alone.
    const parts = children.map(child => {
      const float = child.hasAttribute("data-underlay-float")
      const height = float ? (hiddenFloat(child) ? 0 : child.offsetHeight) : child.getBoundingClientRect().height
      return {height, float, wide: child.dataset.underlayFloat === "wide"}
    })
    const gap = parseFloat(getComputedStyle(this.el).rowGap) || 0
    const floats = parts.filter(part => part.float).map(part => part.height)
    const i = edgeIndex(parts, this.side)
    const corner = this.side === "top" ? "borderBottomLeftRadius" : "borderTopLeftRadius"
    const up = lifts(parts, gap)
    const lifted = children
      .map((child, i) => [child, measured(up[i])])
      .filter(([child]) => child.hasAttribute("data-underlay-float") || child.hasAttribute("data-underlay-lift"))
    return {
      value,
      lifted,
      float: measured(floatRoom(floats, gap)),
      edge: i < 0 ? "0px" : `${parts[i].height}px`,
      radius: i < 0 ? "0px" : getComputedStyle(children[i])[corner],
    }
  },
  // Writes what was read, where it differs from what is there. Says
  // whether the room a list keeps has changed.
  write({value, float, edge, radius, lifted}) {
    let room = false
    const targets = this.targets()
    if (this.stack) this.slide(targets, parseFloat(float))
    for (const el of targets) {
      room = this.set(el, this.property, value) || room
      if (this.stack) room = this.set(el, `${this.property}-float`, float) || room
    }
    if (this.stack) {
      for (const [el, lift] of lifted) this.set(el, "--under-float-lift", lift)
      this.set(this.el, `${this.property}-edge`, edge)
      this.set(this.el, `${this.property}-radius`, radius)
    }
    return room
  },
  // Says on the lists and the stack which way the room is going, before
  // it is written, so that the slide takes that way's timing.
  slide(targets, room) {
    const before = this.room ?? 0
    this.room = room
    if (room === before) return
    const way = room > before || this.el.querySelector(`:scope > [${GAVE_WAY}]`) ? "in" : "out"
    for (const el of [this.el, ...targets]) {
      keep(this, el)
      el.setAttribute(WAY, way)
    }
  },
  set(el, name, value) {
    own(this, el, name)
    if (!this.written.has(el)) this.written.set(el, new Set())
    this.written.get(el).add(name)
    if (el.style.getPropertyValue(name) === value) return false
    keep(this, el)
    el.style.setProperty(name, value)
    return true
  },
  updated() {
    if (!this.watching) return
    this.observe()
    schedule(this)
  },
  destroyed() {
    if (!this.watching) return
    this.watching = false
    this.parts.disconnect()
    if (sizes) for (const el of this.watched) sizes.unobserve(el)
    for (const el of this.watched) hooks.delete(el)
    let room = false
    for (const [el, names] of this.written) {
      for (const name of names) {
        if (owners.get(el)?.get(name) !== this) continue
        owners.get(el).delete(name)
        if (el.style.getPropertyValue(name) === "") continue
        el.style.removeProperty(name)
        room = room || el !== this.el
      }
    }
    if (room) changed()
  },
}
