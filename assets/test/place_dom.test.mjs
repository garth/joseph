// A page that connects again sends its place and keeps the message in
// sight where it stood (assets/js/place.js, and the `ScrollBottom` and
// `ScrollTarget` hooks in assets/js/hooks.js).
//
// This runs LiveView's own client in a real browser, with a stand-in for
// the websocket that plays the server's part, as
// stale_copies_dom.test.mjs does. The page's LiveSocket takes its
// `params` as app.js gives them to its own, and place.test.mjs holds
// app.js to that. The two lists are the dashboard's, which scrolls in
// itself, and the History page's, which scrolls with the page.
//
// It needs playwright-core in dev/screenshots/node_modules and a
// Chromium, as ptt_dom.test.mjs does, and is skipped without either.
// DOM_TEST_BROWSER=webkit runs it in Playwright's WebKit, the engine of
// every browser on an iPhone.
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

const engine = process.env.DOM_TEST_BROWSER === "webkit" ? "webkit" : "chromium"
const chrome = chromiumPath()
const skip = !existsSync(driver)
  ? "playwright-core is not installed in dev/screenshots"
  : engine === "chromium" && !chrome
    ? "no Chromium found; set CHROMIUM_PATH"
    : !Object.values(FILES).every(existsSync)
      ? "the Phoenix and LiveView scripts are not in deps"
      : false

const ORIGIN = "http://joseph.test"
const VIEW = "phx-view"
const TOPIC = `lv:${VIEW}`

// The window is 400 pixels tall. The dashboard's list is 300 tall and
// scrolls in itself; the History page's is as tall as its messages.
const PAGE = `<!doctype html>
<html><head><style>
  body { margin: 0; }
  #messages { height: 300px; overflow-y: auto; }
  #messages > *, #history-messages > * { margin-bottom: 14px; }
</style></head><body>
<div id="${VIEW}" data-phx-main data-phx-session="session" data-phx-static="static"></div>
<script type="module">
  import {Socket} from "/phoenix.mjs"
  import {LiveSocket} from "/phoenix_live_view.esm.js"
  import {ScrollBottom, ScrollTarget} from "/js/hooks.js"
  import {place} from "/js/place.js"

  // The websocket. What the page sends is kept for the test to read, and
  // the test says what comes back.
  const server = (window.server = {sent: [], sockets: []})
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
      this.readyState = 3
      setTimeout(() => this.onclose?.({code: code || 1000, wasClean: true}), 0)
    }
  }
  server.say = message => server.sockets.at(-1).onmessage({data: JSON.stringify(message)})
  // The connection is lost without a word.
  server.lose = () => {
    const socket = server.sockets.at(-1)
    socket.readyState = 3
    socket.onclose({code: 1006, wasClean: false})
  }

  // The place goes in as app.js gives it to its own LiveSocket.
  const liveSocket = new LiveSocket("/live", Socket, {
    transport: Transport,
    hooks: {ScrollBottom, ScrollTarget},
    params: view => ({place: place(view)}),
    rejoinAfterMs: () => 10,
  })
  liveSocket.connect()
  window.liveSocket = liveSocket

  window.frames = count =>
    new Promise(resolve => {
      const step = () => (count-- > 0 ? requestAnimationFrame(step) : resolve())
      step()
    })
  window.ready = true
</script>
</body></html>`

// The two lists, as the pages draw them.
const LISTS = {
  dashboard: {
    id: "messages",
    open: '<div id="messages" phx-hook="ScrollBottom" phx-update="stream" data-filter="all" data-earlier="false" data-place="',
  },
  history: {
    id: "history-messages",
    open: '<div id="history-messages" phx-hook="ScrollTarget" phx-update="stream" data-place="',
  },
}

// What the server renders for a page that joins: the list with its place
// and messages `from` to `to`, each 80 pixels tall but for those in
// `tall`, which a reaction has made taller.
const rendered = (list, place, from, to, tall = {}) => {
  const numbers = Array.from({length: to - from + 1}, (_, index) => from + index)
  return {
    s: [LISTS[list].open, '">', "</div>"],
    0: place,
    1: {
      s: ['<div id="messages-', '" style="height: ', 'px">message ', "</div>"],
      k: {
        ...Object.fromEntries(numbers.map((n, index) => [index, {0: `${n}`, 1: `${tall[n] || 80}`, 2: `${n}`}])),
        kc: numbers.length,
      },
      stream: ["0", numbers.map(n => [`messages-${n}`, -1, null, false]), []],
    },
  }
}

async function open(t) {
  const {chromium, webkit} = await import(pathToFileURL(driver).href)
  const browser = engine === "webkit" ? await webkit.launch() : await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const context = await browser.newContext({viewport: {width: 400, height: 400}})
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (FILES[pathname]) {
      return route.fulfill({contentType: "text/javascript", body: readFileSync(FILES[pathname], "utf8")})
    }
    if (pathname.startsWith("/js/")) {
      // The app's modules import one another with and without `.js`.
      const file = [join(js, pathname.slice(4)), join(js, pathname.slice(4) + ".js")].find(existsSync)
      if (file) return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({contentType: "text/html", body: PAGE})
  })
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  await page.goto(`${ORIGIN}/page`)
  await page.waitForFunction(() => window.ready)
  return page
}

// The next join that the page has sent, once it has.
async function joined(page, from = 0) {
  const handle = await page.waitForFunction(from => {
    const index = window.server.sent.findIndex((message, at) => at >= from && message[3] === "phx_join")
    return index < 0 ? null : {index, message: window.server.sent[index]}
  }, from)
  return handle.jsonValue()
}

// Answers a join with the page as the server draws it, and waits for its
// last message to be there.
async function answer(page, join, response, last) {
  const [ref] = join.message
  await page.evaluate(message => window.server.say(message), [ref, ref, TOPIC, "phx_reply", {status: "ok", response: {rendered: response}}])
  await page.waitForFunction(id => document.getElementById(id), `messages-${last}`)
  await page.evaluate(() => window.frames(3))
}

// Scrolls what the list scrolls in: the list itself or the page.
const scroll = (page, list, top) =>
  page.evaluate(
    async ([id, top]) => {
      const el = id === "messages" ? document.getElementById(id) : document.scrollingElement
      el.scrollTop = top < 0 ? el.scrollHeight : top
      await window.frames(3)
    },
    [LISTS[list].id, top],
  )

// Where the list stands: the number of the first message that reaches
// into what the reader sees, where its top is, and how far the end is.
const sight = (page, list) =>
  page.evaluate(id => {
    const el = document.getElementById(id)
    const scroller = id === "messages" ? el : document.scrollingElement
    const edge = id === "messages" ? el.getBoundingClientRect().top : 0
    const first = Array.from(el.children).find(item => item.getBoundingClientRect().bottom > edge)
    return {
      first: first.id,
      top: Math.round(first.getBoundingClientRect().top),
      toEnd: Math.round(scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight),
    }
  }, LISTS[list].id)

// The page loses its connection, joins again and is sent `response`.
async function comeBack(page, first, response, last) {
  await page.evaluate(() => window.server.lose())
  const second = await joined(page, first.index + 1)
  await answer(page, second, response, last)
  return second
}

for (const list of ["dashboard", "history"]) {
  const place = `${list}:3f2a:1`

  test(`the ${list} page sends its place when it joins again, and not before`, {skip}, async t => {
    // Review of #299, point 5: nothing failed when app.js did not send it.
    const page = await open(t)
    const first = await joined(page)
    assert.equal(first.message[4].params.place, null)
    await answer(page, first, rendered(list, place, 1, 40), 40)

    const second = await comeBack(page, first, rendered(list, place, 1, 40), 40)
    assert.equal(second.message[4].params.place, place)
  })

  test(`a message in sight on the ${list} page stays put when one above it has grown`, {skip}, async t => {
    // Review of #299, point 3: a reaction that came while the page was
    // away makes an earlier message taller, and everything after it moved
    // down by as much.
    const page = await open(t)
    const first = await joined(page)
    await answer(page, first, rendered(list, place, 1, 40), 40)
    await scroll(page, list, 1000)
    const before = await sight(page, list)
    assert.equal(before.first, "messages-11")

    // Message 3 is 60 taller, and three more came.
    await comeBack(page, first, rendered(list, place, 1, 43, {3: 140}), 43)
    const after = await sight(page, list)
    assert.deepEqual({first: after.first, top: after.top}, {first: before.first, top: before.top})

    // And again, as the reader has scrolled on meanwhile.
    await page.evaluate(() => window.server.lose())
    await scroll(page, list, 2000)
    const later = await sight(page, list)
    const third = await joined(page, (await joined(page, first.index + 1)).index + 1)
    await answer(page, third, rendered(list, place, 1, 44, {3: 140, 5: 200}), 44)
    const last = await sight(page, list)
    assert.deepEqual({first: last.first, top: last.top}, {first: later.first, top: later.top})
  })

  test(`a reader at the end of the ${list} page is not held back from it`, {skip}, async t => {
    const page = await open(t)
    const first = await joined(page)
    await answer(page, first, rendered(list, place, 1, 40), 40)
    await scroll(page, list, -1)
    const before = await sight(page, list)
    assert.equal(before.toEnd, 0)

    await comeBack(page, first, rendered(list, place, 1, 43, {3: 140}), 43)
    const after = await sight(page, list)
    if (list === "dashboard") {
      // The conversation keeps to its end, so the newest message is in
      // sight.
      assert.equal(after.toEnd, 0)
    } else {
      // The History page leaves the page where the browser has it. What
      // came is under the last message the reader had, which has moved
      // down with the one that grew.
      assert.deepEqual({first: after.first, top: after.top}, {first: before.first, top: before.top + 60})
    }
  })
}
