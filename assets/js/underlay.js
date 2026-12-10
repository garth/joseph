// Measures something that floats over a list, so the list can be padded
// by as much and scroll under it (the "scrolling under the glass" rules
// in app.css).
//
// The element names a custom property in data-underlay, such as
// --conversation-bottom for the message box and what floats with it. The
// hook keeps that property on <html> at the element's height in pixels,
// as the element grows and shrinks: the message box as lines are typed,
// the strip above the conversation when a filter is on. When the element
// goes, so does the property, and the style sheet's own value applies.
//
// The property is on <html> and not on the list, because LiveView takes
// away what it did not render when it next draws an element.
//
// A stack also has an edge: the bar nearest the open part of the list
// (the last one in an upper stack, the first in a lower one). The frost
// behind the stack takes that bar's rounded outline where it meets the
// open part, so the hook writes the bar's height and corner radius as
// `<property>-edge` and `<property>-edge-radius`.
//
// Something marked data-underlay-float (the "Working" line over the
// message box) floats outside the stack, over the list. It is no part of
// the stack's height or its frost, but the list is padded for it as well,
// with the stack's gap, so the end of the last message is not left under
// it.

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

// The room the list keeps for a stack `height` pixels tall, with the
// heights of what floats beside it and the gap between them.
export const room = (height, floats, gap) =>
  floats.filter(h => h > 0).reduce((total, h) => total + h + gap, height)

// Which hook last took each property. On the way from one page to the
// next, the new page's element may be measured before the old one is told
// it has gone, and the old one must then leave the property alone.
const owners = new Map()

// Tells the lists that the room at their ends has changed, so that one
// that is at its end can stay there (ScrollBottom in hooks.js). The
// padding changes no size an observer would see.
const changed = property =>
  window.dispatchEvent(new CustomEvent("joseph:underlay", {detail: {property}}))

export const Underlay = {
  mounted() {
    this.property = this.el.dataset.underlay
    if (!this.property) return
    owners.set(this.property, this)
    this.side = this.el.classList.contains("under-top") ? "top" : "bottom"
    this.measure = () => {
      const root = document.documentElement.style
      const children = [...this.el.children]
      const parts = children.map(child => ({
        height: child.getBoundingClientRect().height,
        float: child.hasAttribute("data-underlay-float"),
      }))
      const gap = parseFloat(getComputedStyle(this.el).rowGap) || 0
      const floats = parts.filter(part => part.float).map(part => part.height)
      const i = edgeIndex(parts, this.side)
      const corner = this.side === "top" ? "borderBottomLeftRadius" : "borderTopLeftRadius"
      const edge = i < 0 ? "0px" : `${parts[i].height}px`
      const radius = i < 0 ? "0px" : getComputedStyle(children[i])[corner]
      if (edge !== this.edge || radius !== this.radius) {
        this.edge = edge
        this.radius = radius
        root.setProperty(`${this.property}-edge`, edge)
        root.setProperty(`${this.property}-edge-radius`, radius)
      }
      const value = measured(room(this.el.getBoundingClientRect().height, floats, gap))
      if (value === this.value) return
      this.value = value
      root.setProperty(this.property, value)
      changed(this.property)
    }
    this.observer = new ResizeObserver(this.measure)
    // A part that comes or goes may leave the stack's height as it was
    // (the floating line) and still change the edge or the room.
    this.parts = new MutationObserver(() => {
      this.observe()
      this.measure()
    })
    this.parts.observe(this.el, {childList: true})
    this.observe()
    this.measure()
  },
  // The stack and what floats beside it: the stack's own height leaves
  // the floating parts out, so they are watched one by one.
  observe() {
    this.observer.disconnect()
    this.observer.observe(this.el)
    for (const child of this.el.querySelectorAll(":scope > [data-underlay-float]")) this.observer.observe(child)
  },
  updated() {
    if (!this.measure) return
    this.observe()
    this.measure()
  },
  destroyed() {
    if (!this.observer) return
    this.observer.disconnect()
    this.parts.disconnect()
    if (owners.get(this.property) !== this) return
    owners.delete(this.property)
    const root = document.documentElement.style
    for (const suffix of ["", "-edge", "-edge-radius"]) root.removeProperty(this.property + suffix)
    changed(this.property)
  },
}
