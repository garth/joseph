// The end of speech in a dictation that a pause ends (pause.js,
// Joseph.Dictation.Turn), with the Dictation hook in a real browser: after
// a short quiet the hook asks the dictation channel, and the answer makes
// that one pause shorter or longer. The channel is a stand-in, and the
// level of each frame from Chromium's fake microphone is replaced with
// the one the test sets, so the test says when there is speech.
//
// It needs playwright-core in dev/screenshots/node_modules and a Chromium,
// as dictation_dom.test.mjs does, and is skipped, saying why, without.
import {test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {homedir} from "node:os"
import {join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"

const root = fileURLToPath(new URL("../..", import.meta.url))
const js = join(root, "assets", "js")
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

// getUserMedia needs a secure context, which localhost is.
const ORIGIN = "http://localhost:9"

// The dictation channel: it records what the hook pushes and when, joins
// when a test says so, and hands the hook what the test says the server
// sent.
const SOCKET = `
const receiver = () => {
  const handlers = {}
  const push = {
    receive(status, fn) {
      handlers[status] = fn
      return push
    },
  }
  return {push, handlers}
}
export function userSocket() {
  return {
    channel(topic, params) {
      const join = receiver()
      const handlers = {}
      const channel = {
        pushed: [],
        join: () => join.push,
        joinOk: reply => join.handlers.ok(reply),
        on(event, fn) {
          handlers[event] = fn
        },
        says: (event, payload) => handlers[event](payload),
        onError() {},
        push(event, payload) {
          if (event !== "audio") channel.pushed.push({event, payload, at: performance.now()})
          return receiver().push
        },
        leave() {},
      }
      window.channels.push(channel)
      return channel
    },
  }
}
`

const PAGE = `<!doctype html>
<html><head></head><body>
<form><textarea id="message-body"></textarea></form>
<div id="message-dictation" data-box="message-body" data-message="message-note">
  <button type="button" data-dictation-button>Dictate</button>
  <span data-dictation-status></span>
  <span data-dictation-time></span>
</div>
<p id="message-note" hidden></p>
<script type="module">
  window.channels = []
  window.level = 0.01
  const {Dictation} = await import("/js/dictation.js")
  const hook = Object.create(Dictation)
  hook.el = document.getElementById("message-dictation")
  hook.pushEvent = (event, payload, reply) => reply({token: "token"})
  hook.mounted()
  // Each frame's level is the test's.
  hook.captured = function (frame) {
    return Dictation.captured.call(this, {...frame, level: window.level})
  }
  window.hook = hook
  window.pushed = name => (channels[0] ? channels[0].pushed.filter(p => p.event === name) : [])
  window.ready = true
</script>
</body></html>`

async function open(t) {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({
    executablePath: chrome,
    args: [
      "--use-fake-device-for-media-stream",
      "--use-fake-ui-for-media-stream",
      "--autoplay-policy=no-user-gesture-required",
    ],
  })
  t.after(() => browser.close())
  const context = await browser.newContext()
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    if (pathname === "/js/user_socket.js") return route.fulfill({contentType: "text/javascript", body: SOCKET})
    if (pathname.startsWith("/js/")) {
      const file = join(js, pathname.slice(4))
      if (existsSync(file)) return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.ready)
  return page
}

// Starts the assistant's dictation, joins its channel with what the
// server says of the turn model, lets it hear the room and then speech.
async function speak(page, turn) {
  await page.evaluate(() => hook.assist())
  await page.waitForFunction(() => channels.length === 1 && hook.state === "listening")
  await page.evaluate(turn => channels[0].joinOk({max_seconds: 120, turn}), turn)
  await page.waitForTimeout(400)
  await page.evaluate(() => (window.level = 0.5))
  await page.waitForTimeout(700)
  await page.evaluate(() => (window.level = 0.01))
}

// How long after the hook's question the dictation stopped.
const stoppedAfter = page =>
  page.evaluate(() => Math.round(pushed("stopping")[0].at - pushed("quiet")[0].at))

test("a short quiet after speech asks the server, with the quiet's length", {skip}, async t => {
  const page = await open(t)
  await speak(page, true)
  await page.waitForFunction(() => pushed("quiet").length === 1)
  const [{payload}] = await page.evaluate(() => pushed("quiet"))
  assert.equal(payload.seq, 1)
  assert.ok(payload.ms >= 300 && payload.ms < 500, `ms was ${payload.ms}`)
})

test("with no answer, as in shadow mode, the pause is as long as it always was", {skip}, async t => {
  const page = await open(t)
  await speak(page, true)
  await page.waitForFunction(() => pushed("stopping").length === 1)
  const after = await stoppedAfter(page)
  assert.ok(after > 1000 && after < 1600, `stopped after ${after} ms`)
  assert.equal((await page.evaluate(() => pushed("stopping")))[0].payload.why, "pause")
})

test("a sentence that sounded finished ends the dictation sooner", {skip}, async t => {
  const page = await open(t)
  await speak(page, true)
  await page.waitForFunction(() => pushed("quiet").length === 1)
  await page.evaluate(() => channels[0].says("turn", {seq: 1, verdict: "finished", wait: 600}))
  await page.waitForFunction(() => pushed("stopping").length === 1)
  const after = await stoppedAfter(page)
  assert.ok(after < 700, `stopped after ${after} ms`)
  const [{payload}] = await page.evaluate(() => pushed("stopping"))
  assert.equal(payload.why, "pause")
  assert.ok(payload.trace.some(entry => entry.startsWith("turn-finished@")))
})

test("one that sounded unfinished keeps it open through a longer pause", {skip}, async t => {
  const page = await open(t)
  await speak(page, true)
  await page.waitForFunction(() => pushed("quiet").length === 1)
  await page.evaluate(() => channels[0].says("turn", {seq: 1, verdict: "unfinished", wait: 3000}))
  await page.waitForTimeout(1800)
  assert.equal(await page.evaluate(() => hook.state), "listening")

  // The user goes on, and the server is told; the next pause is an
  // ordinary one, asked about anew.
  await page.evaluate(() => (window.level = 0.5))
  await page.waitForFunction(() => pushed("speech").length === 1)
  await page.evaluate(() => (window.level = 0.01))
  await page.waitForFunction(() => pushed("quiet").length === 2)
  assert.equal((await page.evaluate(() => pushed("quiet")))[1].payload.seq, 2)
  await page.waitForFunction(() => pushed("stopping").length === 1)
  const after = await page.evaluate(() => Math.round(pushed("stopping")[0].at - pushed("quiet")[1].at))
  assert.ok(after > 1000 && after < 1600, `stopped after ${after} ms`)
})

test("an answer to an older question, or one that is not a verdict, changes nothing", {skip}, async t => {
  const page = await open(t)
  await speak(page, true)
  await page.waitForFunction(() => pushed("quiet").length === 1)
  await page.evaluate(() => {
    channels[0].says("turn", {seq: 0, verdict: "finished", wait: 400})
    channels[0].says("turn", {seq: 1, verdict: "send it now", wait: 400})
    channels[0].says("turn", {seq: 1, verdict: "finished", wait: "400"})
    channels[0].says("turn", {})
  })
  await page.waitForFunction(() => pushed("stopping").length === 1)
  const after = await stoppedAfter(page)
  assert.ok(after > 1000, `stopped after ${after} ms`)
  const [{payload}] = await page.evaluate(() => pushed("stopping"))
  assert.ok(!payload.trace.some(entry => entry.startsWith("turn-")))
})

test("a server without the turn model is asked nothing", {skip}, async t => {
  const page = await open(t)
  await speak(page, false)
  await page.waitForFunction(() => pushed("stopping").length === 1)
  assert.equal(await page.evaluate(() => pushed("quiet").length + pushed("speech").length), 0)
})
