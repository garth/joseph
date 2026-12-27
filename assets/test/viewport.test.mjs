// Tests for assets/js/viewport.js. There is no iPhone to run them on, so
// they feed the script the numbers each browser is known or said to give.
//
// Run with: node --test assets/test/
// `mix test` runs them too when node is installed
// (test/joseph_web/assets_test.exs).
import {test} from "node:test"
import assert from "node:assert/strict"
import {KEYBOARD_MIN, RECHECK, editable, initialState, revealBy, sheetBottom, step, watchViewport} from "../js/viewport.js"

// An iPhone 14 in Safari: 664 with the bars showing, 745 with them away.
const PHONE = {width: 390, height: 664, offsetTop: 0, scale: 1, layoutHeight: 664, editing: false, touch: true}

// Feeds `step` one look after another and gives the last answer.
function run(...looks) {
  let state = initialState()
  let keyboard
  for (const look of looks) ({state, keyboard} = step(state, look))
  return keyboard
}

test("Safari: the visual viewport shrinks and innerHeight does not", () => {
  const keyboard = run(PHONE, {...PHONE, editing: true, height: 328})
  assert.deepEqual(keyboard, {height: 328, inset: 336, offsetTop: 0})
})

test("Safari: the offset the browser moved the page by is passed on", () => {
  const keyboard = run(PHONE, {...PHONE, editing: true, height: 328, offsetTop: 211.5})
  assert.equal(keyboard.offsetTop, 212)
})

test("Home Screen app: innerHeight shrinks with the keyboard", () => {
  const closed = {...PHONE, height: 797, layoutHeight: 797}
  const opened = {...closed, editing: true, height: 461, layoutHeight: 461}
  assert.deepEqual(run(closed, opened), {height: 461, inset: 336, offsetTop: 0})
})

test("Home Screen app: a field that had the focus from the start", () => {
  const closed = {...PHONE, editing: true, height: 797, layoutHeight: 797}
  const opened = {...closed, height: 461, layoutHeight: 461}
  assert.equal(run(closed), null)
  assert.equal(run(closed, opened).height, 461)
})

test("no keyboard without a field in focus, whatever the numbers say", () => {
  // iOS 26 can leave the visual viewport short and moved after the
  // keyboard has closed.
  assert.equal(run(PHONE, {...PHONE, height: 328, offsetTop: 40}), null)
})

test("the browser's bars and a hardware keyboard's strip are not a keyboard", () => {
  const bars = {...PHONE, height: 745, layoutHeight: 745}
  assert.equal(run(bars, {...PHONE, editing: true}), null)
  assert.equal(run(PHONE, {...PHONE, editing: true, height: 664 - 55}), null)
  assert.equal(run(PHONE, {...PHONE, editing: true, height: 664 - KEYBOARD_MIN}), null)
  assert.notEqual(run(PHONE, {...PHONE, editing: true, height: 664 - KEYBOARD_MIN - 1}), null)
})

test("pinch zoom changes nothing and is not remembered", () => {
  const zoomed = {...PHONE, scale: 2, height: 332, width: 195, editing: true}
  const state = initialState()
  const result = step(state, zoomed)
  assert.equal(result.keyboard, undefined)
  assert.equal(result.state, state)
  // A zoomed look at a tall viewport must not become the full height.
  const tall = step(state, {...PHONE, scale: 1.5, height: 2000}).state
  assert.equal(step(tall, {...PHONE, editing: true}).keyboard, null)
})

test("rotation: each width has a full height of its own", () => {
  const portrait = {...PHONE, height: 797, layoutHeight: 797}
  const landscape = {...PHONE, width: 844, height: 340, layoutHeight: 340}
  // Turned on its side with no keyboard: shorter, and not a keyboard.
  assert.equal(run(portrait, {...landscape, editing: true}), null)
  // The keyboard in landscape, where innerHeight shrinks with it.
  const typing = {...landscape, editing: true, height: 140, layoutHeight: 140}
  assert.deepEqual(run(portrait, landscape, typing), {height: 140, inset: 200, offsetTop: 0})
  // Back upright, the keyboard is measured against the upright height.
  const upright = {...portrait, editing: true, height: 461, layoutHeight: 461}
  assert.deepEqual(run(portrait, landscape, typing, upright), {height: 461, inset: 336, offsetTop: 0})
})

test("rotation with the keyboard open, where innerHeight stays", () => {
  const landscape = {...PHONE, width: 844, height: 140, layoutHeight: 340, editing: true}
  assert.deepEqual(run(PHONE, landscape), {height: 140, inset: 200, offsetTop: 0})
})

test("desktop: a window made shorter with a field in focus is not a keyboard", () => {
  const desktop = {width: 1280, height: 900, offsetTop: 0, scale: 1, layoutHeight: 900, editing: true, touch: false}
  assert.equal(run(desktop), null)
  assert.equal(run(desktop, {...desktop, height: 500, layoutHeight: 500}), null)
})

test("Android: the visual viewport shrinks and the window does not", () => {
  const keyboard = run(PHONE, {...PHONE, editing: true, height: 380})
  assert.deepEqual(keyboard, {height: 380, inset: 284, offsetTop: 0})
})

test("Android: closing the keyboard with the back button leaves the focus", () => {
  const typing = {...PHONE, editing: true, height: 380}
  assert.equal(run(PHONE, typing, {...PHONE, editing: true}), null)
})

test("editable: what a keyboard opens for", () => {
  assert.equal(editable(null), false)
  assert.equal(editable({tagName: "TEXTAREA"}), true)
  assert.equal(editable({tagName: "TEXTAREA", readOnly: true}), false)
  assert.equal(editable({tagName: "INPUT", type: "text"}), true)
  assert.equal(editable({tagName: "INPUT"}), true)
  assert.equal(editable({tagName: "INPUT", type: "checkbox"}), false)
  assert.equal(editable({tagName: "INPUT", type: "submit"}), false)
  assert.equal(editable({tagName: "INPUT", type: "password", disabled: true}), false)
  assert.equal(editable({tagName: "BUTTON"}), false)
  assert.equal(editable({tagName: "BODY"}), false)
  assert.equal(editable({tagName: "DIV", isContentEditable: true}), true)
})

test("revealBy: only ever scrolls down, and only as far as needed", () => {
  const keyboard = {height: 328, inset: 336, offsetTop: 0}
  assert.equal(revealBy(300, keyboard), 0)
  assert.equal(revealBy(600, keyboard), 280)
  assert.equal(revealBy(600, {...keyboard, offsetTop: 280}), 0)
})

// A stand-in for the browser, as far as watchViewport uses one.
function browser({fills = true, touch = true, height = 664} = {}) {
  const target = () => {
    const listeners = {}
    return {
      listeners,
      addEventListener: (name, fn) => (listeners[name] ||= []).push(fn),
      fire: name => (listeners[name] || []).forEach(fn => fn({type: name})),
    }
  }
  const classes = new Set()
  const timers = new Map()
  let nextTimer = 1
  // An element as far as the script writes on one. `writes` counts what
  // was written on it.
  const element = () => {
    const style = new Map()
    const el = {
      writes: 0,
      values: style,
      style: {
        getPropertyValue: name => style.get(name) ?? "",
        setProperty: (name, value) => (el.writes++, style.set(name, value)),
        removeProperty: name => style.delete(name),
      },
    }
    return el
  }
  // The page (#app) and its header, which take the measurements.
  const page = () => {
    const app = element()
    app.header = element()
    app.querySelectorAll = selector => (selector === ":scope > header" ? [app.header] : [])
    return app
  }
  const app = page()
  const style = app.values

  const win = {
    ...target(),
    innerHeight: height,
    scrollY: 0,
    scrolls: [],
    fills,
    app,
    page,
    style,
    classes,
    visualViewport: {...target(), width: 390, height, offsetTop: 0, scale: 1},
    matchMedia: () => ({matches: touch}),
    setTimeout: (fn, delay) => (timers.set(nextTimer, {fn, delay}), nextTimer++),
    clearTimeout: id => timers.delete(id),
    scrollTo: (x, y) => {
      win.scrolls.push(["to", x, y])
      win.scrollY = y
    },
    scrollBy: (x, y) => {
      win.scrolls.push(["by", x, y])
      win.scrollY += y
    },
  }
  win.document = {
    ...target(),
    activeElement: null,
    documentElement: {
      clientHeight: height,
      classList: {
        add: name => classes.add(name),
        remove: name => classes.delete(name),
        contains: name => classes.has(name),
      },
      // Nothing is written on <html>: a write there would throw.
      style: {},
    },
    getElementById: id => (id === "app" ? win.app : null),
    querySelector: selector => (selector === ".app-fill" && win.fills ? {} : null),
    // The overlay sheets that are open (win.sheets).
    querySelectorAll: selector => (selector === ".widgets-panel" ? win.sheets : []),
  }
  win.sheets = []
  win.element = element
  // Runs every timer that is waiting, as the passing of time would.
  win.wait = () => {
    const waiting = [...timers.entries()]
    timers.clear()
    waiting.forEach(([, {fn}]) => fn())
  }
  win.waiting = () => [...timers.values()].map(timer => timer.delay)
  win.focus = element => {
    win.document.activeElement = element
    win.document.fire("focusin")
  }
  win.blur = () => {
    win.document.activeElement = {tagName: "BODY"}
    win.document.fire("focusout")
  }
  return win
}

const field = (bottom = 0) => ({tagName: "TEXTAREA", getBoundingClientRect: () => ({bottom})})

test("a browser with no visual viewport is left alone", () => {
  const win = browser()
  win.visualViewport = undefined
  watchViewport(win)
  assert.deepEqual(win.listeners, {})
})

test("the dashboard shrinks when the keyboard opens and grows back when it closes", () => {
  const win = browser()
  watchViewport(win)
  win.focus(field())
  assert.equal(win.style.size, 0)

  win.visualViewport.height = 328
  win.visualViewport.fire("resize")
  assert.equal(win.style.get("--viewport-height"), "328px")
  assert.equal(win.style.get("--keyboard-inset"), "336px")
  assert.equal(win.style.get("--viewport-offset-top"), "0px")
  assert.ok(win.classes.has("keyboard-open"))
  assert.deepEqual(win.scrolls, [])

  win.blur()
  win.visualViewport.height = 664
  win.wait()
  assert.equal(win.style.size, 0)
  assert.equal(win.classes.size, 0)
})

test("the measurements go on the page and its header, and are written once", () => {
  const win = browser()
  const kept = []
  watchViewport(win, {keep: element => kept.push(element)})
  win.focus(field())
  win.visualViewport.height = 328
  win.visualViewport.fire("resize")
  const {app} = win
  assert.equal(app.header.values.get("--viewport-offset-top"), "0px")
  assert.equal(app.header.values.get("--viewport-height"), "328px")
  // LiveView is told of each of the two, once.
  assert.deepEqual(kept, [app, app.header])
  assert.equal(app.writes, 3)

  // Every later look that finds the keyboard as it was writes nothing.
  win.wait()
  win.visualViewport.fire("scroll")
  assert.equal(app.writes, 3)
  assert.equal(app.header.writes, 3)
  assert.deepEqual(kept, [app, app.header])

  win.visualViewport.height = 300
  win.visualViewport.fire("resize")
  assert.equal(app.values.get("--viewport-height"), "300px")
  assert.equal(app.values.get("--keyboard-inset"), "364px")
  assert.equal(app.writes, 5)
})

test("a page drawn afresh while the keyboard is open takes the measurements", () => {
  const win = browser()
  const kept = []
  watchViewport(win, {keep: element => kept.push(element)})
  win.focus(field())
  win.visualViewport.height = 328
  win.visualViewport.fire("resize")
  const old = win.app

  // A live navigation: another page, with another #app.
  win.app = win.page()
  win.fire("phx:page-loading-stop")
  assert.equal(win.app.values.get("--viewport-height"), "328px")
  assert.equal(win.app.header.values.get("--keyboard-inset"), "336px")
  assert.deepEqual(kept, [old, old.header, win.app, win.app.header])

  win.blur()
  win.visualViewport.height = 664
  win.wait()
  assert.equal(win.app.values.size, 0)
  assert.equal(win.app.header.values.size, 0)
  assert.equal(win.classes.size, 0)
})

test("a page with no #app only gets the class", () => {
  const win = browser()
  win.app = null
  watchViewport(win)
  win.focus(field())
  win.visualViewport.height = 328
  win.visualViewport.fire("resize")
  assert.ok(win.classes.has("keyboard-open"))
  win.blur()
  win.visualViewport.height = 664
  win.wait()
  assert.equal(win.classes.size, 0)
})

test("the keyboard is found with no resize event at all", () => {
  const win = browser({height: 797})
  watchViewport(win)
  win.focus(field())
  assert.deepEqual(win.waiting(), RECHECK)
  // The keyboard comes up, innerHeight goes with it and nothing fires.
  win.visualViewport.height = 461
  win.innerHeight = 461
  win.document.documentElement.clientHeight = 461
  win.wait()
  assert.equal(win.style.get("--viewport-height"), "461px")

  // And it goes away as quietly.
  win.blur()
  win.visualViewport.height = 797
  win.wait()
  assert.equal(win.style.size, 0)
})

test("the dashboard is put back at the top when the browser scrolls it", () => {
  const win = browser()
  watchViewport(win)
  win.focus(field())
  win.visualViewport.height = 328
  win.visualViewport.offsetTop = 200
  win.scrollY = 136
  // A browser that does as it is told: the offset goes with the scroll.
  const scrollTo = win.scrollTo
  win.scrollTo = (x, y) => {
    scrollTo(x, y)
    win.visualViewport.offsetTop = 0
  }
  win.visualViewport.fire("scroll")
  assert.deepEqual(win.scrolls, [["to", 0, 0]])
  assert.equal(win.style.get("--viewport-offset-top"), "0px")
})

test("the dashboard follows a visual viewport the browser will not move back", () => {
  const win = browser()
  watchViewport(win)
  win.focus(field())
  win.visualViewport.height = 328
  win.visualViewport.offsetTop = 200
  win.visualViewport.fire("scroll")
  assert.deepEqual(win.scrolls, [["to", 0, 0]])
  assert.equal(win.style.get("--viewport-offset-top"), "200px")
})

test("moving from one field to the next does not close anything", () => {
  const win = browser()
  watchViewport(win)
  win.focus(field())
  win.visualViewport.height = 328
  win.visualViewport.fire("resize")
  win.blur()
  assert.equal(win.style.get("--viewport-height"), "328px")
  win.focus(field())
  win.wait()
  assert.equal(win.style.get("--viewport-height"), "328px")
})

test("pinch zoom does not resize the page, with or without the keyboard", () => {
  const win = browser()
  watchViewport(win)
  win.focus(field())
  win.visualViewport.height = 332
  win.visualViewport.width = 195
  win.visualViewport.scale = 2
  win.visualViewport.fire("resize")
  win.wait()
  assert.equal(win.style.size, 0)

  Object.assign(win.visualViewport, {height: 328, width: 390, scale: 1})
  win.visualViewport.fire("resize")
  assert.equal(win.style.get("--viewport-height"), "328px")
  Object.assign(win.visualViewport, {height: 164, width: 195, scale: 2})
  win.visualViewport.fire("resize")
  assert.equal(win.style.get("--viewport-height"), "328px")
})

test("rotation: the page returns to full height and the keyboard still works after", () => {
  const win = browser({height: 797})
  watchViewport(win)
  win.focus(field())
  win.visualViewport.height = 461
  win.visualViewport.fire("resize")
  assert.equal(win.style.get("--viewport-height"), "461px")

  // Turned on its side: the keyboard closes and the field loses the focus.
  win.blur()
  Object.assign(win.visualViewport, {width: 844, height: 340})
  win.innerHeight = 340
  win.document.documentElement.clientHeight = 340
  win.fire("orientationchange")
  win.wait()
  assert.equal(win.style.size, 0)

  win.focus(field())
  win.visualViewport.height = 140
  win.innerHeight = 140
  win.wait()
  assert.equal(win.style.get("--viewport-height"), "140px")
})

test("a session page keeps its scroll, moves its header and shows the field", () => {
  const win = browser({fills: false})
  watchViewport(win)
  win.scrollY = 300
  // The field's bottom is 600px down the window, under the keyboard.
  win.focus(field(600))
  win.visualViewport.height = 328
  win.visualViewport.fire("resize")
  assert.equal(win.style.get("--keyboard-inset"), "336px")
  assert.deepEqual(win.scrolls, [["by", 0, 280]])

  // The browser moves the visual viewport; the header follows, and the
  // reader is not scrolled a second time.
  win.visualViewport.offsetTop = 120
  win.visualViewport.fire("scroll")
  assert.equal(win.style.get("--viewport-offset-top"), "120px")
  assert.equal(win.scrolls.length, 1)
})

test("a session page leaves a field the browser already showed where it is", () => {
  const win = browser({fills: false})
  watchViewport(win)
  win.focus(field(500))
  win.visualViewport.height = 328
  win.visualViewport.offsetTop = 200
  win.visualViewport.fire("resize")
  assert.deepEqual(win.scrolls, [])
})

test("the terminal shows its bottom edge, where the prompt and the keys are, not its hidden field", () => {
  const win = browser({fills: false})
  watchViewport(win)
  const terminal = {getBoundingClientRect: () => ({bottom: 700})}
  const hidden = {...field(100), closest: selector => (selector === "[data-terminal]" ? terminal : null)}
  win.focus(hidden)
  win.visualViewport.height = 328
  win.visualViewport.fire("resize")
  assert.deepEqual(win.scrolls, [["by", 0, 380]])
})

test("desktop and a browser that resizes the page itself see no change", () => {
  const win = browser({touch: false, height: 900})
  watchViewport(win)
  win.focus(field())
  win.visualViewport.height = 500
  win.innerHeight = 500
  win.document.documentElement.clientHeight = 500
  win.fire("resize")
  win.wait()
  assert.equal(win.style.size, 0)
  assert.equal(win.classes.size, 0)
  assert.deepEqual(win.scrolls, [])
})

test("sheetBottom: where a fixed sheet's bottom edge goes", () => {
  // Safari: the layout viewport keeps its height and the keyboard covers
  // its lower part.
  assert.equal(sheetBottom(664, 0, 328), 336)
  // ...and the browser has moved the visible part down by 100.
  assert.equal(sheetBottom(664, 100, 328), 236)
  // A Home Screen app whose layout viewport shrank with the keyboard.
  assert.equal(sheetBottom(328, 0, 328), 0)
  assert.equal(sheetBottom(300, 0, 328), 0)
})

test("an open overlay sheet takes the measurements and sits on the keyboard", () => {
  const win = browser()
  const kept = []
  watchViewport(win, {keep: element => kept.push(element)})
  const sheet = win.element()
  win.sheets = [sheet]
  const shown = []
  const input = {...field(700), closest: selector => (selector === ".widgets-panel" ? sheet : null), scrollIntoView: options => shown.push(options)}
  win.focus(input)
  win.visualViewport.height = 328
  win.visualViewport.fire("resize")

  assert.equal(sheet.values.get("--viewport-height"), "328px")
  assert.equal(sheet.values.get("--keyboard-bottom"), "336px")
  // The page's own elements do not get the sheet's fourth.
  assert.equal(win.app.values.has("--keyboard-bottom"), false)
  assert.ok(kept.includes(sheet))
  // The field is shown by scrolling the sheet's body, not the page, and
  // only once.
  assert.deepEqual(win.scrolls, [])
  assert.deepEqual(shown, [{block: "nearest"}])
  win.wait()
  assert.equal(shown.length, 1)

  win.blur()
  win.visualViewport.height = 664
  win.wait()
  assert.equal(sheet.values.size, 0)
  assert.equal(win.classes.size, 0)
})

test("a sheet on a page that scrolls as a document leaves the page where it is", () => {
  const win = browser({fills: false})
  watchViewport(win)
  win.scrollY = 300
  const sheet = win.element()
  win.sheets = [sheet]
  const input = {...field(700), closest: selector => (selector === ".widgets-panel" ? sheet : null), scrollIntoView: () => {}}
  win.focus(input)
  win.visualViewport.height = 328
  win.visualViewport.offsetTop = 40
  win.visualViewport.fire("resize")
  assert.deepEqual(win.scrolls, [])
  assert.equal(sheet.values.get("--keyboard-bottom"), "296px")
})
