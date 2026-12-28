// Keeps the page above the on-screen keyboard.
//
// Safari on an iPhone does not make the page shorter when the keyboard
// opens. It draws the keyboard over the page and moves the visual viewport
// (the part of the page left on screen) down to show the field, which takes
// the header off the screen. Neither `dvh` nor the viewport meta tag
// changes that there, so this script is the only thing that can.
//
// While a keyboard is open the script puts the class `keyboard-open` on
// <html>, and on the page (#app) and its header:
//
//   --viewport-height      the height left above the keyboard
//   --keyboard-inset       how much shorter that is than the full height
//   --viewport-offset-top  how far the browser has moved the visual
//                          viewport down the page
//
// app.css uses them. A page that fills the screen (.app-fill, the
// dashboard) becomes as tall as what is left and is put back at the top.
// Any other page (a session) keeps scrolling as a document: its header
// follows the visual viewport, and the field with the focus is brought
// above the keyboard.
//
// An overlay's sheet (.widgets-panel, JosephWeb.OverlayComponents) is
// fixed at the end of <body>, outside the page, so it gets the three as
// well, and a fourth:
//
//   --keyboard-bottom      how far above the bottom of the layout
//                          viewport (what a fixed element is placed in)
//                          the visible part ends
//
// which is where its bottom edge goes on a phone, so that it sits on the
// keyboard rather than under it. A field in a sheet is brought into view
// by scrolling the sheet's body, not the page behind it.
//
// The three are on the two elements that use them and not on <html>: a
// custom property is inherited, so one written there made the browser
// work out the style of everything on the page again, every message of a
// long conversation included, each time the keyboard came or went.
// app.css registers them as not inherited, so they stop where they are
// written. LiveView takes away a style it did not render when it next
// draws an element, so `keep` (app.js) has it leave these two alone, and
// each look writes them again on a page that has just been drawn.
//
// How a keyboard is told from anything else is in `step` below.

// A visual viewport this much shorter than the full height is a keyboard.
// The browser's own bars are shorter than this, and so is the strip an
// iPhone shows above a hardware keyboard.
export const KEYBOARD_MIN = 120

// The keyboard takes a moment to open and close, and on an iPhone the
// visual viewport is only resized at the end of that, sometimes with no
// event at all in an app on the Home Screen. So after anything that may
// have moved the keyboard, the page is looked at again at these delays (ms).
export const RECHECK = [50, 150, 350, 700, 1200]

const NOT_TYPED = new Set([
  "button", "checkbox", "color", "file", "hidden", "image", "radio", "range", "reset", "submit",
])

// Whether a keyboard would open for this element.
export function editable(element) {
  if (!element) return false
  const tag = (element.tagName || "").toLowerCase()
  if (tag === "textarea") return !element.readOnly && !element.disabled
  if (tag === "input") {
    return !element.readOnly && !element.disabled && !NOT_TYPED.has((element.type || "text").toLowerCase())
  }
  return element.isContentEditable === true
}

// One look at the viewport. `state` is what earlier looks left behind and
// `now` is what the browser says:
//
//   width, height, offsetTop, scale  the visual viewport
//   layoutHeight   the larger of window.innerHeight and the root element's
//                  clientHeight
//   editing        whether a field that takes typing has the focus
//   touch          whether this is a touch screen
//
// The answer is {state, keyboard}. `keyboard` is null when the keyboard is
// closed, {height, inset, offsetTop} when it is open, and undefined when
// the page is pinch-zoomed, which means "leave everything as it is".
//
// The keyboard is open when a field has the focus and the visual viewport
// is much shorter than the full height. The full height is the largest of:
//
// - `layoutHeight`. In Safari neither of its two parts shrinks for the
//   keyboard, and that used to be the whole test.
// - On a touch screen, the tallest visual viewport seen so far at this
//   width. In an app on an iPhone's Home Screen, innerHeight (and `dvh`)
//   can shrink with the keyboard, and then the first is no use. It is kept
//   for each width, so turning the phone starts again and turning it back
//   finds the old one. A mouse can make a window shorter at the same width,
//   which is no keyboard, so this is left out without a touch screen.
//
// The focus is asked for because iOS 26 can leave the visual viewport short
// and moved down after the keyboard has closed. Without a field in focus
// there is no keyboard, whatever the numbers say.
export function step(state, now) {
  if (Math.abs(now.scale - 1) > 0.01) return {state, keyboard: undefined}

  const width = Math.round(now.width)
  const seen = Math.max(state.heights[width] || 0, now.height)
  const heights = seen === state.heights[width] ? state.heights : {...state.heights, [width]: seen}

  const full = Math.max(now.layoutHeight, now.touch ? seen : 0)
  const inset = full - now.height
  const open = now.editing && inset > KEYBOARD_MIN

  const keyboard = open
    ? {height: Math.round(now.height), inset: Math.round(inset), offsetTop: Math.max(0, Math.round(now.offsetTop))}
    : null

  return {state: {heights}, keyboard}
}

export function initialState() {
  return {heights: {}}
}

// How far the document has to scroll down for the bottom of an element to
// be above the keyboard. `bottom` is the element's, from
// getBoundingClientRect. Never negative: an element already in view is
// left where the browser or the reader put it.
// How far above the bottom of the layout viewport the visible part ends,
// for a fixed sheet's bottom edge. In Safari the layout viewport keeps its
// height and the keyboard covers its lower part; in an app on the Home
// Screen it can shrink with the keyboard, and then this is about 0.
export function sheetBottom(layoutHeight, offsetTop, height) {
  return Math.max(0, Math.round(layoutHeight - offsetTop - height))
}

export function revealBy(bottom, keyboard, margin = 8) {
  return Math.max(0, Math.round(bottom + margin - (keyboard.offsetTop + keyboard.height)))
}

const PROPERTIES = ["--viewport-height", "--keyboard-inset", "--viewport-offset-top"]
const SHEET_PROPERTIES = [...PROPERTIES, "--keyboard-bottom"]

// What an overlay's sheet is drawn with (JosephWeb.OverlayComponents).
const SHEET = ".widgets-panel"

// The terminal's touch keys, which stay above the keyboard while any of the
// terminal shows (.terminal-keys in app.css).
const KEYS = "[data-terminal-keys]"

// `keep` is told of each element the script writes on, once, so that
// LiveView can be made to leave its style alone.
export function watchViewport(win = window, {keep = () => {}} = {}) {
  const viewport = win.visualViewport
  if (!viewport) return

  const doc = win.document
  const root = doc.documentElement
  const touch = win.matchMedia ? win.matchMedia("(pointer: coarse)").matches : false

  let state = initialState()
  let open = false
  // The elements that carry the measurements now.
  let written = new Set()
  const kept = new WeakSet()

  // The page and its header, which are the two that use the measurements.
  const targets = () => {
    const app = doc.getElementById("app")
    return app ? [app, ...app.querySelectorAll(":scope > header")] : []
  }

  // The overlay sheets that are open.
  const sheets = () => (doc.querySelectorAll ? [...doc.querySelectorAll(SHEET)] : [])
  const keys = () => (doc.querySelectorAll ? [...doc.querySelectorAll(KEYS)] : [])

  const writeOn = (element, values) => {
    if (!kept.has(element)) {
      kept.add(element)
      keep(element)
    }
    for (const [name, value] of values) {
      if (element.style.getPropertyValue(name) !== value) element.style.setProperty(name, value)
    }
  }

  // Writes the measurements where they are not there already, so a look
  // that finds nothing changed writes nothing.
  const write = (values, sheetValues) => {
    const page = targets()
    const open = [...sheets(), ...keys()]
    for (const element of page) writeOn(element, values)
    for (const element of open) writeOn(element, sheetValues)
    written = new Set([...page, ...open])
  }
  // What was last brought above the keyboard, and at which height.
  let revealed = null

  const look = () => ({
    width: viewport.width,
    height: viewport.height,
    offsetTop: viewport.offsetTop,
    scale: viewport.scale,
    layoutHeight: Math.max(win.innerHeight || 0, root.clientHeight || 0),
    editing: editable(doc.activeElement),
    touch,
  })

  const close = () => {
    root.classList.remove("keyboard-open")
    for (const element of new Set([...written, ...targets(), ...sheets(), ...keys()])) {
      for (const name of SHEET_PROPERTIES) element.style.removeProperty(name)
    }
    written = new Set()
  }

  // On a page that scrolls as a document, the field in focus goes above
  // the keyboard. For the terminal that is its bottom edge, where the prompt
  // and the touch keys are, and not its hidden field. Done once for each
  // field (and again if the keyboard grows), so the reader can scroll away
  // after.
  const reveal = keyboard => {
    const active = doc.activeElement
    if (!active || !active.getBoundingClientRect) return
    if (revealed && revealed.element === active && revealed.height <= keyboard.height) return
    revealed = {element: active, height: keyboard.height}

    const target = (active.closest && active.closest("[data-terminal]")) || active
    const by = revealBy(target.getBoundingClientRect().bottom, keyboard)
    if (by > 0) win.scrollBy(0, by)
  }

  // A field in an overlay's sheet: the sheet is fixed, so scrolling the
  // page would not move it. Once the sheet has its new height, its body
  // scrolls as far as it needs to for the field to show. Done once for
  // each field, as for a page.
  const revealInSheet = (active, keyboard) => {
    if (revealed && revealed.element === active && revealed.height <= keyboard.height) return
    revealed = {element: active, height: keyboard.height}
    const show = () => active.isConnected !== false && active.scrollIntoView?.({block: "nearest"})
    if (win.requestAnimationFrame) win.requestAnimationFrame(show)
    else show()
  }

  const update = () => {
    const result = step(state, look())
    state = result.state
    const keyboard = result.keyboard
    if (keyboard === undefined) return

    if (keyboard === null) {
      if (open) close()
      open = false
      revealed = null
      return
    }

    open = true
    let offsetTop = keyboard.offsetTop
    const fills = doc.querySelector(".app-fill") !== null

    if (fills && (win.scrollY !== 0 || offsetTop !== 0)) {
      // The page is exactly as tall as what is left, so it belongs at the
      // top. If the browser will not move the visual viewport back, the
      // offset that remains moves the page down to it (app.css).
      win.scrollTo(0, 0)
      offsetTop = Math.max(0, Math.round(viewport.offsetTop))
    }

    if (!root.classList.contains("keyboard-open")) root.classList.add("keyboard-open")
    const values = [
      ["--viewport-height", `${keyboard.height}px`],
      ["--keyboard-inset", `${keyboard.inset}px`],
      ["--viewport-offset-top", `${offsetTop}px`],
    ]
    write(values, [...values, ["--keyboard-bottom", `${sheetBottom(look().layoutHeight, offsetTop, keyboard.height)}px`]])

    const sheet = doc.activeElement?.closest?.(SHEET)
    if (sheet) revealInSheet(doc.activeElement, keyboard)
    else if (!fills) reveal({...keyboard, offsetTop})
  }

  let timers = []
  const recheck = () => {
    for (const timer of timers) win.clearTimeout(timer)
    timers = RECHECK.map(delay => win.setTimeout(update, delay))
  }

  // A resize event can come before the new height can be read.
  const soon = () => {
    update()
    if (win.requestAnimationFrame) win.requestAnimationFrame(update)
  }

  const moved = () => {
    soon()
    recheck()
  }

  viewport.addEventListener("resize", soon)
  viewport.addEventListener("scroll", update)
  // Between two fields the focus is nowhere for an instant, so a field
  // that loses it is not looked at until the next one has it.
  doc.addEventListener("focusin", moved)
  doc.addEventListener("focusout", recheck)
  win.addEventListener("resize", moved)
  win.addEventListener("orientationchange", moved)
  win.addEventListener("pageshow", moved)
  win.addEventListener("phx:page-loading-stop", moved)
  update()
}
