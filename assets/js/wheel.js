// Turns a stream of wheel events into whole lines to scroll.
//
// A trackpad sends an event on about every frame, each a few pixels, and
// goes on sending them after the fingers lift. A mouse wheel sends one
// event a notch, of about a hundred pixels or of three lines. Both are
// added up here in pixels, and a line is scrolled each time a line's
// height has been reached, so the distance follows the gesture and not
// the number of events.

const LINE = 1
const PAGE = 2

// A gesture that has paused for this long starts again from nothing.
const IDLE = 400

// The most a stream may scroll: a page at once, and this many pages a
// second after that. What is over is dropped, so a flick cannot queue up
// scrolling that carries on after it has ended.
const PAGES_PER_SECOND = 5

export function wheelLines() {
  let remainder = 0
  let last = null
  let allowance = null

  // The lines to scroll for one event: negative is up, 0 is nothing yet.
  // `lineHeight` is in pixels and `rows` is the height of the screen.
  return (event, {lineHeight, rows}) => {
    // A pinch on a trackpad arrives as a wheel event with Ctrl held.
    if (event.ctrlKey || !event.deltaY || !(lineHeight > 0) || !(rows > 0)) return 0

    let pixels = event.deltaY
    if (event.deltaMode === LINE) pixels *= lineHeight
    else if (event.deltaMode === PAGE) pixels *= lineHeight * rows

    const time = event.timeStamp
    const elapsed = last === null ? Infinity : Math.max(0, time - last)
    last = time

    if (elapsed > IDLE || Math.sign(pixels) !== Math.sign(remainder)) remainder = 0
    remainder += pixels

    const lines = Math.trunc(remainder / lineHeight)
    remainder -= lines * lineHeight
    if (lines === 0) return 0

    allowance = allowance === null ? rows : Math.min(rows, allowance + elapsed / 1000 * PAGES_PER_SECOND * rows)
    const allowed = Math.min(Math.abs(lines), Math.floor(allowance))
    allowance -= allowed
    if (allowed < Math.abs(lines)) remainder = 0
    return Math.sign(lines) * allowed
  }
}
