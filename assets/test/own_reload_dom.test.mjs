// LiveView's own reload waits for a page that is busy, and the page gets
// a new connection in its place (holdOwnReload in assets/js/stale_page.js).
//
// This runs LiveView's own client in a real browser, with a stand-in for
// the websocket that plays the server's part, as stale_copies_dom.test.mjs
// does. The connection dies without a word: the page sends an event, no
// answer comes, and after thirty seconds LiveView gives up and means to
// reload the page five to ten seconds later. The browser's clock is the
// test's, so none of that is waited for.
//
// holdOwnReload wraps a function of LiveView's that is not part of what
// it promises. The first test here is LiveView by itself, with a page
// that is not busy: it fails when LiveView reloads by another way, and
// the others fail when the hold no longer catches the reload.
//
// It needs playwright-core in dev/screenshots/node_modules and a Chromium,
// as ptt_dom.test.mjs does, and is skipped without either.
import {test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {homedir} from "node:os"
import {join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"

const root = fileURLToPath(new URL("../..", import.meta.url))
const js = join(root, "assets", "js")
const driver = join(root, "dev", "screenshots", "node_modules", "playwright-core", "index.mjs")
const FILES = {
  "/js/stale_page.js": join(js, "stale_page.js"),
  "/phoenix.mjs": join(root, "deps", "phoenix", "priv", "static", "phoenix.mjs"),
  "/phoenix_live_view.esm.js": join(root, "deps", "phoenix_live_view", "priv", "static", "phoenix_live_view.esm.js"),
}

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
    : !Object.values(FILES).every(existsSync)
      ? "the Phoenix and LiveView scripts are not in deps"
      : false

const ORIGIN = "http://joseph.test"
const VIEW = "phx-view"
const TOPIC = `lv:${VIEW}`
// The longest the page in these tests holds a reload back.
const MAX_MS = 120_000

// The page the server renders has one element, whose hook sends an event
// when the test says so, as the Dictation hook asks for its token. The
// page is busy while window.busy says so, which stands for a dictation in
// hand, and takes the hold as app.js does.
const PAGE = `<!doctype html>
<html><head></head><body>
<div id="${VIEW}" data-phx-main data-phx-session="session" data-phx-static="static"></div>
<script type="module">
  import {Socket} from "/phoenix.mjs"
  import {LiveSocket} from "/phoenix_live_view.esm.js"
  import {holdOwnReload} from "/js/stale_page.js"

  // The websocket. What the page sends is kept for the test to read, and
  // the test says what comes back. A dead one takes what it is sent and
  // says nothing, not even that it has closed.
  const server = (window.server = {sent: [], sockets: [], dead: false})
  class Transport {
    constructor() {
      this.readyState = 0
      server.sockets.push(this)
      setTimeout(() => {
        this.readyState = 1
        this.onopen?.({})
      }, 0)
    }
    send(data) {
      server.sent.push(JSON.parse(data))
    }
    close(code) {
      if (server.dead) {
        this.readyState = 2
        return
      }
      this.readyState = 3
      setTimeout(() => this.onclose?.({code: code || 1000, wasClean: true}), 0)
    }
  }
  server.say = message => server.sockets.at(-1).onmessage({data: JSON.stringify(message)})

  window.answers = 0
  window.reconnects = 0
  const Ask = {
    mounted() {
      window.ask = () => this.pushEvent("ask", {}, () => window.answers++)
    },
    reconnected() {
      window.reconnects++
    },
  }

  const liveSocket = new LiveSocket("/live", Socket, {transport: Transport, hooks: {Ask}})
  window.busy = false
  holdOwnReload(liveSocket, () => window.busy, {lookMs: 1000, maxMs: ${MAX_MS}})
  liveSocket.connect()
  window.liveSocket = liveSocket
  window.ready = true
</script>
</body></html>`

const rendered = {s: ['<div id="ask" phx-hook="Ask"></div>']}

// Opens the page with the browser's clock in the test's hands. `loads`
// counts how often the page was loaded.
async function open(t) {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const context = await browser.newContext()
  const loads = {count: 0}
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (FILES[pathname]) {
      return route.fulfill({contentType: "text/javascript", body: readFileSync(FILES[pathname], "utf8")})
    }
    loads.count++
    return route.fulfill({contentType: "text/html", body: PAGE})
  })
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  await page.clock.install()
  await page.goto(`${ORIGIN}/page`)
  await page.waitForFunction(() => window.ready)
  return {page, loads}
}

// The next message of this kind that the page has sent, once it has.
async function sent(page, event, from = 0) {
  const handle = await page.waitForFunction(
    ([event, from]) => {
      const index = window.server.sent.findIndex((message, at) => at >= from && message[3] === event)
      return index < 0 ? null : {index, message: window.server.sent[index]}
    },
    [event, from],
  )
  return handle.jsonValue()
}

const say = (page, message) => page.evaluate(message => window.server.say(message), message)

// The server answers the page's next join. Gives where to look for what
// the page sends after it.
async function joinView(page, from = 0) {
  const joined = await sent(page, "phx_join", from)
  const [ref] = joined.message
  await say(page, [ref, ref, TOPIC, "phx_reply", {status: "ok", response: {rendered}}])
  await page.waitForFunction(() => window.liveSocket.main?.isConnected() && window.ask)
  return joined.index + 1
}

// The connection dies, and the page sends an event over it that gets no
// answer. Thirty seconds later LiveView gives up on it.
async function askInVain(page, from) {
  await page.evaluate(() => {
    window.server.dead = true
    window.ask()
  })
  await sent(page, "event", from)
  await page.clock.runFor(31_000)
  await page.evaluate(() => (window.server.dead = false))
}

// The page is loaded again, with nothing of the first page in it.
async function reloaded(page, loads) {
  await page.waitForFunction(() => window.ready && window.server.sent.length <= 1)
  assert.equal(loads.count, 2)
}

test("LiveView reloads a page whose event got no answer", {skip}, async t => {
  const {page, loads} = await open(t)
  const from = await joinView(page)
  await askInVain(page, from)
  assert.equal(loads.count, 1)
  // Five to ten seconds later.
  await page.clock.runFor(11_000)
  await reloaded(page, loads)
})

test("a busy page gets a new connection in the reload's place, and keeps it", {skip}, async t => {
  const {page, loads} = await open(t)
  const from = await joinView(page)
  await page.evaluate(() => (window.busy = true))
  await askInVain(page, from)

  // The dead connection is given up, though it never said that it closed,
  // and the page joins again over a new one.
  await page.clock.runFor(3_000)
  assert.equal(await page.evaluate(() => window.server.sockets.length), 2)
  const after = await joinView(page, from)
  assert.equal(await page.evaluate(() => window.reconnects), 1)
  await page.clock.runFor(20_000)
  assert.equal(loads.count, 1)

  // An event gets its answer again.
  await page.evaluate(() => window.ask())
  const {message} = await sent(page, "event", after)
  await say(page, [message[0], message[1], TOPIC, "phx_reply", {status: "ok", response: {}}])
  await page.waitForFunction(() => window.answers === 1)

  // The page is busy no longer, and is connected: nothing to put right.
  await page.evaluate(() => (window.busy = false))
  await page.clock.runFor(30_000)
  assert.equal(loads.count, 1)
  assert.equal(await page.evaluate(() => window.liveSocket.main.isConnected()), true)
})

test("a page that found no connection while it was busy is reloaded when it is busy no longer", {skip}, async t => {
  const {page, loads} = await open(t)
  const from = await joinView(page)
  await page.evaluate(() => (window.busy = true))
  await askInVain(page, from)
  // It tries a new connection, and the server does not answer its join.
  await page.clock.runFor(3_000)
  await sent(page, "phx_join", from)
  await page.clock.runFor(40_000)
  assert.equal(loads.count, 1)

  await page.evaluate(() => (window.busy = false))
  await page.clock.runFor(13_000)
  await reloaded(page, loads)
})

test("a page that stays busy is reloaded all the same in the end", {skip}, async t => {
  const {page, loads} = await open(t)
  const from = await joinView(page)
  await page.evaluate(() => (window.busy = true))
  await askInVain(page, from)
  await page.clock.runFor(MAX_MS - 40_000)
  assert.equal(loads.count, 1)
  await page.clock.runFor(40_000 + 13_000)
  await reloaded(page, loads)
})
