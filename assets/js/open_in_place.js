// Opens a terminal in `element` without moving the page. ghostty-web takes
// the focus as it opens, once at once and once in a timer, and a browser
// scrolls to what gets the focus. On a phone the terminal is below a
// request for permission, whose first lines would then be out of view.
export function openInPlace(term, element) {
  element.focus = () => HTMLElement.prototype.focus.call(element, {preventScroll: true})
  try {
    term.open(element)
  } finally {
    // Timers run in order, so ghostty-web's own has run before this one.
    setTimeout(() => delete element.focus, 0)
  }
}
