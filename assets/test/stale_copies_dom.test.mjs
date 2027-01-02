// A page that connects again shows what the server sent it then, and
// nothing from before (assets/js/stale_copies.js).
//
// This runs LiveView's own client in a real browser, with a stand-in for
// the websocket that plays the server's part. It goes through what a
// phone does when the app comes back after the server has dropped its
// connection: the page reports that it is on screen over the dead
// connection, takes a change that was waiting for it, learns that the
// connection is gone, joins again and reports once more. Without the
// guard the reply to that last report writes the page's old copy over the
// new one: the text goes back and the list gets an entry that is no
// longer on its page, after the newest one.
//
// The page takes the guard as app.js does, as its LiveSocket's
// dom.onPatchStart, and stale_copies.test.mjs holds app.js to that. A
// page opened with ?unguarded has none: give open/2 that to see which of
// these LiveView fails by itself, and whether a newer LiveView still
// needs the guard.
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
  "/js/stale_copies.js": join(js, "stale_copies.js"),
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

// The page the server renders: a line of text, a note, a list that is a
// stream and shows its newest three entries, and a part of its own, as a
// function component is, which LiveView leaves out of a change that does
// not touch it. The Report hook is on the
// element that holds them all, as the Visibility hook once was, and reports
// when it is told to and when the page has connected again.
const PAGE = `<!doctype html>
<html><head></head><body>
<div id="${VIEW}" data-phx-main data-phx-session="session" data-phx-static="static"></div>
<script type="module">
  import {Socket} from "/phoenix.mjs"
  import {LiveSocket} from "/phoenix_live_view.esm.js"
  import {staleCopyGuard} from "/js/stale_copies.js"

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
  // The connection is lost without a word, as it is when the server gave
  // it up while the page was frozen.
  server.lose = () => {
    const socket = server.sockets.at(-1)
    socket.readyState = 3
    socket.onclose({code: 1006, wasClean: false})
  }

  const Report = {
    mounted() {
      // With a function for the reply, so that a report that gets none
      // is not an error of the page's.
      window.report = () => {
        this.pushEvent("report", {}, () => {})
      }
    },
    reconnected() {
      window.report()
    },
  }

  // The same for a second LiveView on the page.
  const Side = {
    mounted() {
      window.sideReport = () => {
        this.pushEvent("report", {}, () => {})
      }
    },
  }

  // The guard goes in as app.js gives it to its own LiveSocket.
  const unguarded = new URLSearchParams(window.location.search).has("unguarded")
  const liveSocket = new LiveSocket("/live", Socket, {
    transport: Transport,
    hooks: {Report, Side},
    dom: unguarded ? {} : {onPatchStart: staleCopyGuard()},
    // A view whose process has stopped joins again at once.
    rejoinAfterMs: () => 10,
  })
  liveSocket.connect()
  window.liveSocket = liveSocket
  window.ready = true
</script>
</body></html>`

const entry = id => ({0: `item-${id}`, 1: `Entry ${id}`})

// A LiveView of its own inside the page's, which keeps its connection
// when the page's view joins again (a sticky one).
const SIDE = "side"
const SIDE_TOPIC = `lv:${SIDE}`
const side = `<div id="${SIDE}" data-phx-session="side-session" data-phx-static="side-static" data-phx-sticky></div>`

// A form whose values LiveView sends again when the view has joined,
// before it draws the page it was sent.
const form = '<form id="form" phx-change="changed"><input name="q" value="kept" /></form>'

// What the server renders for a page that joins, with the second LiveView
// or the form after it when asked.
const rendered = (text, note, ids, part, after = "") => ({
  s: [
    '<div id="whole" phx-hook="Report"><p id="text">',
    '</p><p id="note">',
    '</p><ul id="list" phx-update="stream">',
    "</ul>",
    `</div>${after}`,
  ],
  0: text,
  1: note,
  2: {
    s: ['<li id="', '">', "</li>"],
    k: {...Object.fromEntries(ids.map((id, index) => [index, entry(id)])), kc: ids.length},
    stream: ["0", ids.map(id => [`item-${id}`, -1, null, false]), []],
  },
  3: {s: ['<section id="part">', "</section>"], r: 1, 0: part},
})

// A change: new text, and a new entry at the end of the list, which takes
// the oldest one off its page.
const change = (text, added, removed) => ({
  0: text,
  2: {k: {0: entry(added), kc: 1}, stream: ["0", [[`item-${added}`, -1, null, false]], [`item-${removed}`]]},
})

async function open(t, query = "") {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const context = await browser.newContext()
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (FILES[pathname]) {
      return route.fulfill({contentType: "text/javascript", body: readFileSync(FILES[pathname], "utf8")})
    }
    return route.fulfill({contentType: "text/html", body: PAGE})
  })
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  await page.goto(`${ORIGIN}/page${query}`)
  await page.waitForFunction(() => window.ready)
  return page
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

const shown = page =>
  page.evaluate(() => ({
    text: document.getElementById("text")?.textContent,
    note: document.getElementById("note")?.textContent,
    part: document.getElementById("part")?.textContent,
    list: Array.from(document.getElementById("list")?.children || [], item => item.id),
  }))

// A transition of LiveView's, as JS.transition and JS.show start one. While
// it runs LiveView keeps what the server sends and applies it afterwards,
// in the order it came.
const HELD = 300
const hold = page =>
  page.evaluate(time => {
    const command = [["transition", {time, transition: [["held"], [], []]}]]
    window.liveSocket.execJS(document.getElementById("note"), JSON.stringify(command))
  }, HELD)

// Goes through the phone's return and gives what the page shows at the end.
// With held, a transition is running when the change and the loss arrive,
// so the change is applied only after the server has answered the join.
async function comeBack(page, {held = false} = {}) {
  const first = await sent(page, "phx_join")
  const [join] = first.message
  await say(page, [join, join, TOPIC, "phx_reply", {status: "ok", response: {rendered: rendered("one", "", [1, 2, 3], "early")}}])
  await page.waitForFunction(() => document.getElementById("text")?.textContent === "one")

  // The page is back on screen and says so, over a connection that the
  // server has given up. Then it takes the change that was waiting.
  await page.evaluate(() => window.report())
  const lost = await sent(page, "event", first.index)
  if (held) await hold(page)
  await say(page, [join, null, TOPIC, "diff", change("two", 4, 1)])
  await page.evaluate(() => window.server.lose())

  // It connects again and is sent the page as it is now.
  const second = await sent(page, "phx_join", lost.index)
  const [rejoin] = second.message
  await say(page, [rejoin, rejoin, TOPIC, "phx_reply", {status: "ok", response: {rendered: rendered("three", "", [3, 4, 5], "late")}}])
  await page.waitForFunction(() => document.getElementById("text")?.textContent === "three")
  assert.deepEqual(await shown(page), {text: "three", note: "", part: "late", list: ["item-3", "item-4", "item-5"]})

  // It reports again, and a change arrives before the reply does.
  const report = await sent(page, "event", second.index)
  await say(page, [rejoin, null, TOPIC, "diff", {1: "noted"}])
  await say(page, [rejoin, report.message[1], TOPIC, "phx_reply", {status: "ok", response: {}}])
  await page.waitForFunction(() => document.getElementById("note")?.textContent === "noted")
  return shown(page)
}

test("a page that connects again keeps what it was sent then", {skip}, async t => {
  const page = await open(t)

  assert.deepEqual(await comeBack(page), {
    text: "three",
    note: "noted",
    part: "late",
    list: ["item-3", "item-4", "item-5"],
  })
})

test("a later report finds no old copy either", {skip}, async t => {
  const page = await open(t)
  await comeBack(page)

  const from = await page.evaluate(() => window.server.sent.length)
  await page.evaluate(() => window.report())
  const report = await sent(page, "event", from)
  const [join, ref] = report.message
  await say(page, [join, null, TOPIC, "diff", {1: "noted again"}])
  await say(page, [join, ref, TOPIC, "phx_reply", {status: "ok", response: {}}])
  await page.waitForFunction(() => document.getElementById("note")?.textContent === "noted again")

  assert.deepEqual(await shown(page), {
    text: "three",
    note: "noted again",
    part: "late",
    list: ["item-3", "item-4", "item-5"],
  })
})

test("a change that is applied after the join was answered leaves no old copy", {skip}, async t => {
  // Review of #297, point 1: LiveView applies what the server sends only
  // when no transition is running. A change from before the loss then
  // waits with the join behind it, makes its copy after the server has
  // answered the join, and the join takes the lock off and leaves the copy.
  const page = await open(t)

  assert.deepEqual(await comeBack(page, {held: true}), {
    text: "three",
    note: "noted",
    part: "late",
    list: ["item-3", "item-4", "item-5"],
  })
})

test("another LiveView on the page keeps the change it waits to show", {skip}, async t => {
  // Review of #297, point 2: the view that joins again is not the only one
  // on the page. One inside it that kept its connection has a copy that is
  // in use, and the change in it is shown when its reply comes.
  const page = await open(t)
  const first = await sent(page, "phx_join")
  const [join] = first.message
  await say(page, [join, join, TOPIC, "phx_reply", {status: "ok", response: {rendered: rendered("one", "", [1, 2, 3], "early", side)}}])

  const inner = await sent(page, "phx_join", first.index + 1)
  assert.equal(inner.message[2], SIDE_TOPIC)
  const [sideJoin] = inner.message
  const sideRendered = {s: ['<div id="side-whole" phx-hook="Side"><p id="side-text">', "</p></div>"], 0: "calm"}
  await say(page, [sideJoin, sideJoin, SIDE_TOPIC, "phx_reply", {status: "ok", response: {rendered: sideRendered}}])
  await page.waitForFunction(() => document.getElementById("side-text")?.textContent === "calm")

  // The inner view reports, and a change for it arrives before the reply.
  await page.evaluate(() => window.sideReport())
  const report = await sent(page, "event", inner.index)
  assert.equal(report.message[2], SIDE_TOPIC)
  await say(page, [sideJoin, null, SIDE_TOPIC, "diff", {0: "busy"}])

  // The page's own view stops on the server and joins again, alone.
  await say(page, [join, null, TOPIC, "phx_error", {}])
  const second = await sent(page, "phx_join", report.index)
  assert.equal(second.message[2], TOPIC)
  const [rejoin] = second.message
  await say(page, [rejoin, rejoin, TOPIC, "phx_reply", {status: "ok", response: {rendered: rendered("three", "", [3, 4, 5], "late", side)}}])
  await page.waitForFunction(() => document.getElementById("text")?.textContent === "three")

  // The inner view's reply comes, and with it the change that waited.
  await say(page, [sideJoin, report.message[1], SIDE_TOPIC, "phx_reply", {status: "ok", response: {}}])
  await page.waitForFunction(() => !document.getElementById("side-whole")?.hasAttribute("data-phx-ref-lock"))
  assert.equal(await page.evaluate(() => document.getElementById("side-text").textContent), "busy")
})

test("a report made while the join waits for a form finds no old copy", {skip}, async t => {
  // A view that has joined sends a form's values again and draws the page
  // only when that is answered. The locks are off by then, and an event in
  // between locks its element again before anything is drawn.
  const page = await open(t)
  const first = await sent(page, "phx_join")
  const [join] = first.message
  await say(page, [join, join, TOPIC, "phx_reply", {status: "ok", response: {rendered: rendered("one", "", [1, 2, 3], "early", form)}}])
  await page.waitForFunction(() => document.getElementById("text")?.textContent === "one")

  await page.evaluate(() => window.report())
  const lost = await sent(page, "event", first.index)
  await say(page, [join, null, TOPIC, "diff", change("two", 4, 1)])
  await page.evaluate(() => window.server.lose())

  const second = await sent(page, "phx_join", lost.index)
  const [rejoin] = second.message
  await say(page, [rejoin, rejoin, TOPIC, "phx_reply", {status: "ok", response: {rendered: rendered("three", "", [3, 4, 5], "late", form)}}])

  // The form's values go out, and the page is not drawn yet.
  const recovery = await sent(page, "event", second.index)
  assert.equal(recovery.message[4].type, "form")
  assert.equal((await shown(page)).text, "one")
  await page.evaluate(() => window.report())
  const early = await sent(page, "event", recovery.index + 1)

  // The form is answered, the page is drawn and reports once more.
  await say(page, [rejoin, recovery.message[1], TOPIC, "phx_reply", {status: "ok", response: {}}])
  const late = await sent(page, "event", early.index + 1)
  await say(page, [rejoin, null, TOPIC, "diff", {1: "noted"}])
  await say(page, [rejoin, early.message[1], TOPIC, "phx_reply", {status: "ok", response: {}}])
  await say(page, [rejoin, late.message[1], TOPIC, "phx_reply", {status: "ok", response: {}}])
  await page.waitForFunction(() => document.getElementById("note")?.textContent === "noted")

  assert.deepEqual(await shown(page), {
    text: "three",
    note: "noted",
    part: "late",
    list: ["item-3", "item-4", "item-5"],
  })
})
