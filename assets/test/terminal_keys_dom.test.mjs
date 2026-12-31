// The terminal's touch keys (terminal_keys.js, with the style sheets) in a
// real browser: a press and a hold, a finger that only scrolls, two fingers,
// where the focus stays, Ctrl, and that a desktop has no row.
//
// It needs playwright-core in dev/screenshots/node_modules and a Chromium,
// as ptt_dom.test.mjs does, and is skipped without either.
import {test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {homedir} from "node:os"
import {join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"
import {REPEAT_DELAY, REPEAT_EVERY} from "../js/terminal_keys.js"

const root = fileURLToPath(new URL("../..", import.meta.url))
const assets = join(root, "assets")
const driver = join(root, "dev", "screenshots", "node_modules", "playwright-core", "index.mjs")

function chromiumPath() {
  if (process.env.CHROMIUM_PATH) return process.env.CHROMIUM_PATH
  const cache = join(homedir(), ".cache", "ms-playwright")
  if (!existsSync(cache)) return null
  return (
    readdirSync(cache)
      .filter(name => /^chromium-\d+$/.test(name))
      .sort((a, b) => Number(b.split("-")[1]) - Number(a.split("-")[1]))
      .map(name => join(cache, name, "chrome-linux64", "chrome"))
      .find(existsSync) || null
  )
}

const chrome = chromiumPath()
const skip = !existsSync(driver)
  ? "playwright-core is not installed in dev/screenshots"
  : !chrome
    ? "no Chromium found; set CHROMIUM_PATH"
    : false

const ORIGIN = "http://joseph.test"
const PHONE = {viewport: {width: 360, height: 640}, hasTouch: true, isMobile: true}
const DESKTOP = {viewport: {width: 1280, height: 800}}

const key = (name, extra = "") =>
  `<button type="button" id="${name}" data-terminal-key="${name}" class="glass-btn terminal-key" ${extra}>${name}</button>`

// As JosephWeb.TerminalComponents draws it, with fewer keys.
const PAGE = `<!doctype html>
<html><head><meta name="viewport" content="width=device-width">
<link rel="stylesheet" href="/css/glass.css"><link rel="stylesheet" href="/css/app.css">
<style>* { box-sizing: border-box } body { margin: 0; height: 2000px }</style></head><body>
<div data-terminal class="glass glass-smoked overflow-clip" style="overflow: clip">
  <div id="screen" data-terminal-screen style="height: 400px"><textarea id="field"></textarea></div>
  <div id="row" data-terminal-keys class="terminal-keys">
    ${key("esc")}
    ${key("tab", 'data-terminal-when="plain"')}${key("shift-tab", 'data-terminal-when="ctrl" hidden')}
    <button type="button" id="ctrl" data-terminal-ctrl aria-pressed="false" class="glass-btn terminal-key">Ctrl</button>
    ${key("up", 'data-terminal-when="plain" data-terminal-repeat')}
    ${key("ctrl-c", 'data-terminal-when="ctrl" hidden')}
    ${key("enter")}
  </div>
</div>
<script type="module">
  const {touchKeys, quiet, loud} = await import("/js/terminal_keys.js")
  window.sent = []
  window.refused = 0
  const screen = document.getElementById("screen")
  window.keys = touchKeys(document.getElementById("row"), {
    send: name => window.sent.push(name),
    refused: () => window.refused++,
    touched: () => quiet(screen),
    scroll: by => window.scrollBy(0, by),
  })
  screen.addEventListener("touchstart", () => loud(screen))
  window.keys.enable(true)
  window.ready = true
</script>
</body></html>`

let shared = null

async function open(t, options = PHONE) {
  if (!shared) {
    const {chromium} = await import(pathToFileURL(driver).href)
    shared = await chromium.launch({executablePath: chrome})
  }
  const context = await shared.newContext({...options, reducedMotion: "reduce"})
  t.after(() => context.close())
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    const file = join(assets, pathname)
    if (/^\/(js|css)\//.test(pathname) && existsSync(file)) {
      const contentType = pathname.endsWith(".css") ? "text/css" : "text/javascript"
      return route.fulfill({contentType, body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.ready)
  return page
}

// A finger that comes down on a key and stays for `hold` ms.
async function finger(page, id, {hold = 0} = {}) {
  const box = await page.locator(`#${id}`).boundingBox()
  const at = {x: box.x + box.width / 2, y: box.y + box.height / 2}
  const touch = await page.context().newCDPSession(page)
  const dispatch = (type, touchPoints) => touch.send("Input.dispatchTouchEvent", {type, touchPoints})
  await dispatch("touchStart", [at])
  if (hold) await page.waitForTimeout(hold)
  return {move: (dx, dy) => dispatch("touchMove", [{x: at.x + dx, y: at.y + dy}]), up: () => dispatch("touchEnd", [])}
}

const sent = page => page.evaluate(() => window.sent.splice(0))
const focused = page => page.evaluate(() => document.activeElement.id)

test.after(() => shared?.close())

test("a tap sends its key once and leaves the focus where it was", {skip}, async t => {
  const page = await open(t)
  await page.locator("#up").tap()
  assert.deepEqual(await sent(page), ["up"])
  assert.equal(await focused(page), "")

  await page.evaluate(() => document.getElementById("field").focus())
  for (const id of ["esc", "tab", "up", "enter"]) await page.locator(`#${id}`).tap()
  assert.deepEqual(await sent(page), ["esc", "tab", "up", "enter"])
  assert.equal(await focused(page), "field")
})

test("an arrow that is held repeats until the finger is up or moves away", {skip}, async t => {
  const page = await open(t)
  const held = await finger(page, "up", {hold: REPEAT_DELAY + REPEAT_EVERY * 3})
  await held.move(3, 3)
  await page.waitForTimeout(REPEAT_EVERY * 3)
  await held.up()
  const count = (await sent(page)).length
  assert.ok(count >= 3, `repeated ${count} times`)
  await page.waitForTimeout(REPEAT_EVERY * 3)
  assert.deepEqual(await sent(page), [], "nothing after the finger is up")

  const away = await finger(page, "up", {hold: REPEAT_DELAY + REPEAT_EVERY})
  await away.move(0, -30)
  await sent(page)
  await page.waitForTimeout(REPEAT_EVERY * 3)
  await away.up()
  assert.deepEqual(await sent(page), [], "nothing after it moved away")

  // Only the arrows repeat: a long press on Enter is one Enter.
  const enter = await finger(page, "enter", {hold: REPEAT_DELAY + REPEAT_EVERY * 3})
  await enter.up()
  assert.deepEqual(await sent(page), ["enter"])
})

test("a repeat stops when typing is no longer allowed", {skip}, async t => {
  const page = await open(t)
  const held = await finger(page, "up", {hold: REPEAT_DELAY + REPEAT_EVERY})
  await page.evaluate(() => window.keys.enable(false))
  await sent(page)
  await page.waitForTimeout(REPEAT_EVERY * 3)
  await held.up()
  assert.deepEqual(await sent(page), [])
})

test("a finger that moves off a key sends nothing", {skip}, async t => {
  const page = await open(t)
  const held = () => page.locator("[data-held]").evaluateAll(keys => keys.map(key => key.id))
  const swipe = await finger(page, "enter")
  assert.deepEqual(await held(), ["enter"], "lit while the finger is on it")
  await swipe.move(0, -80)
  assert.deepEqual(await held(), [])
  await swipe.up()
  assert.deepEqual(await sent(page), [])
})

test("a scroll that starts on an arrow scrolls the page and sends nothing, however slow", {skip}, async t => {
  const page = await open(t)
  const swipe = await finger(page, "up")
  // Each step is short of what counts as moving away, for longer than the
  // wait before a repeat.
  for (let y = 1; y <= 12; y++) {
    await swipe.move(0, -y)
    await page.waitForTimeout(REPEAT_DELAY / 8)
  }
  await swipe.move(0, -112)
  await swipe.up()
  assert.deepEqual(await sent(page), [])
  assert.equal(await page.evaluate(() => Math.round(scrollY)), 100)
})

// More than one finger, each with a number of its own.
async function fingers(page) {
  const touch = await page.context().newCDPSession(page)
  const down = new Map()
  return {
    async down(id, on) {
      const box = await page.locator(`#${on}`).boundingBox()
      down.set(id, {id, x: box.x + box.width / 2, y: box.y + box.height / 2})
      await touch.send("Input.dispatchTouchEvent", {type: "touchStart", touchPoints: [...down.values()]})
    },
    // The end of a touch names the finger that comes up.
    async up(id) {
      await touch.send("Input.dispatchTouchEvent", {type: "touchEnd", touchPoints: [down.get(id)]})
      down.delete(id)
    },
  }
}

test("keys pressed with two thumbs are sent in the order they went down", {skip}, async t => {
  const page = await open(t)
  const two = await fingers(page)
  await two.down(1, "up")
  await two.down(2, "enter")
  await two.up(2)
  assert.deepEqual(await sent(page), ["up", "enter"])
  await two.up(1)
  assert.deepEqual(await sent(page), [], "the first is not sent again")

  await two.down(1, "up")
  await two.down(2, "enter")
  await two.up(1)
  await two.up(2)
  assert.deepEqual(await sent(page), ["up", "enter"])
})

test("a page that is left comes back with Ctrl off and nothing pressed", {skip}, async t => {
  const page = await open(t)
  for (const leave of [
    () => window.dispatchEvent(new Event("blur")),
    () => document.dispatchEvent(new Event("visibilitychange")),
  ]) {
    await page.locator("#ctrl").tap()
    const held = await finger(page, "enter")
    await page.evaluate(leave)
    await held.up()
    assert.equal(await page.locator("#ctrl").getAttribute("aria-pressed"), "false")
    assert.equal(await page.evaluate(() => window.keys.typed("c")), "c")
    assert.deepEqual(await sent(page), [])
  }
})

test("a finger that was down when typing was allowed again presses nothing", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => window.keys.enable(false))
  const held = await finger(page, "enter")
  await page.evaluate(() => window.keys.enable(true))
  await held.up()
  assert.deepEqual(await sent(page), [])
})

test("Ctrl swaps the keys for one press, and applies to one typed character", {skip}, async t => {
  const page = await open(t)
  await page.locator("#ctrl").tap()
  assert.equal(await page.locator("#ctrl").getAttribute("aria-pressed"), "true")
  assert.equal(await page.locator("#up").isVisible(), false)
  await page.locator("#ctrl-c").tap()
  assert.deepEqual(await sent(page), ["ctrl-c"])
  assert.equal(await page.locator("#ctrl").getAttribute("aria-pressed"), "false")
  assert.equal(await page.locator("#up").isVisible(), true)

  await page.locator("#ctrl").tap()
  assert.deepEqual(await page.evaluate(() => [window.keys.typed("r"), window.keys.typed("r")]), ["\x12", "r"])

  await page.locator("#ctrl").tap()
  await page.locator("#ctrl").tap()
  assert.equal(await page.evaluate(() => window.keys.typed("r")), "r", "a second press turns it off")
})

test("while typing is not allowed the keys say so and send nothing", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => window.keys.enable(false))
  await page.locator("#enter").tap({force: true})
  await page.locator("#ctrl").tap({force: true})
  assert.deepEqual(await sent(page), [])
  assert.equal(await page.evaluate(() => window.refused), 2)
  assert.equal(await page.locator("#enter").getAttribute("aria-disabled"), "true")
  assert.equal(await page.locator("#ctrl").getAttribute("aria-pressed"), "false")
})

test("a key does not bring back a keyboard that was put away", {skip}, async t => {
  const page = await open(t)
  const mode = () => page.locator("#field").getAttribute("inputmode")
  await page.evaluate(() => document.getElementById("field").focus())

  // Open: nothing changes, or the keyboard would close.
  await page.evaluate(() => document.documentElement.classList.add("keyboard-open"))
  await page.locator("#up").tap()
  assert.equal(await mode(), null)

  await page.evaluate(() => document.documentElement.classList.remove("keyboard-open"))
  await page.locator("#up").tap()
  assert.equal(await mode(), "none")
  assert.equal(await focused(page), "field")

  await page.locator("#screen").tap()
  assert.equal(await mode(), null)
})

test("a click with no touch presses a key, as a screen reader does", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => document.getElementById("enter").click())
  assert.deepEqual(await sent(page), ["enter"])
})

test("the row stays on screen while the terminal goes on below, and above the keyboard", {skip}, async t => {
  const page = await open(t, {...PHONE, viewport: {width: 360, height: 300}})
  const bottom = () => page.evaluate(() => Math.round(document.getElementById("row").getBoundingClientRect().bottom))
  assert.equal(await bottom(), 300)
  await page.evaluate(() => {
    document.documentElement.classList.add("keyboard-open")
    document.getElementById("row").style.setProperty("--keyboard-bottom", "100px")
  })
  assert.equal(await bottom(), 200)
  // At the end of the terminal it is under the screen, and covers nothing.
  await page.evaluate(() => scrollTo(0, 1000))
  const boxes = await page.evaluate(() =>
    ["screen", "row"].map(id => document.getElementById(id).getBoundingClientRect()).map(({top, bottom}) => ({top, bottom}))
  )
  assert.ok(boxes[1].top >= boxes[0].bottom)
})

test("the keys are big enough for a finger, and a desktop has none", {skip}, async t => {
  const phone = await open(t)
  const box = await phone.locator("#up").boundingBox()
  assert.ok(box.height >= 44, `${box.height} px high`)

  const desktop = await open(t, DESKTOP)
  assert.equal(await desktop.locator("#row").isVisible(), false)
})
