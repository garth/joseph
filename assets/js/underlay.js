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

// The height to write for an element `height` pixels tall: whole pixels,
// rounded up so the list is never padded by less than the glass covers.
export const measured = height => `${Math.max(0, Math.ceil(height))}px`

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
    this.measure = () => {
      const value = measured(this.el.getBoundingClientRect().height)
      if (value === this.value) return
      this.value = value
      document.documentElement.style.setProperty(this.property, value)
      changed(this.property)
    }
    this.observer = new ResizeObserver(this.measure)
    this.observer.observe(this.el)
    this.measure()
  },
  updated() {
    if (this.measure) this.measure()
  },
  destroyed() {
    if (!this.observer) return
    this.observer.disconnect()
    if (owners.get(this.property) !== this) return
    owners.delete(this.property)
    document.documentElement.style.removeProperty(this.property)
    changed(this.property)
  },
}
