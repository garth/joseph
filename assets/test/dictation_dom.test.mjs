// The Dictation hook (assets/js/dictation.js) in a real browser, with
// Chromium's fake microphone, a stand-in for LiveView's pushEvent and a
// stand-in for the dictation channel (user_socket.js is served as one).
// It checks what the Pixel test of #223 found: the token's ask, lost with
// a LiveView connection that had died while the phone slept, is asked
// again once LiveView reconnects, and the recording starts before the
// token comes, keeping the first words for the channel.
//
// It needs playwright-core in dev/screenshots/node_modules (run.sh there
// installs it, or `npm install --prefix dev/screenshots`) and a Chromium:
// CHROMIUM_PATH, or the newest in ~/.cache/ms-playwright. Without either
// it is skipped, saying why.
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

// The dictation channel: it records what the hook pushes, and joins when
// a test says so.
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
      const channel = {
        topic,
        params: params(),
        pushed: [],
        left: false,
        join: () => join.push,
        joinOk: () => join.handlers.ok({max_seconds: 120}),
        on() {},
        onError() {},
        push(event, payload) {
          channel.pushed.push(event === "audio" ? "audio:" + new DataView(payload).getUint32(0) : event)
          return receiver().push
        },
        leave() {
          channel.left = true
        },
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
  // Each ask for a token, with the function that answers it.
  window.asks = []
  const {Dictation} = await import("/js/dictation.js")
  const hook = Object.create(Dictation)
  hook.el = document.getElementById("message-dictation")
  hook.pushEvent = (event, payload, reply) => asks.push({event, reply})
  hook.mounted()
  window.hook = hook
  window.answer = (i, token) => asks[i].reply({token})
  window.state = () => ({
    state: hook.state,
    asks: asks.map(a => a.event),
    frames: hook.frames ? hook.frames.length : 0,
    channels: channels.map(c => ({token: c.params.token, pushed: c.pushed.slice(), left: c.left})),
    note: document.getElementById("message-note").hidden ? null : document.getElementById("message-note").textContent,
  })
  window.ready = true
</script>
</body></html>`

async function open(t, {agent} = {}) {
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
  const context = await browser.newContext(agent ? {userAgent: agent} : {})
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

const state = page => page.evaluate(() => window.state())

test("an ask for the token lost with a dead connection is made again once LiveView reconnects", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => hook.start())
  await page.waitForFunction(() => asks.length === 1)
  // The first ask went over the dead socket: nothing answers it. LiveView
  // notices, connects again and tells the hook.
  await page.evaluate(() => {
    hook.disconnected && hook.disconnected()
    hook.reconnected && hook.reconnected()
  })
  assert.deepEqual((await state(page)).asks, ["dictation_token", "dictation_token"])
  await page.evaluate(() => answer(1, "fresh"))
  await page.waitForFunction(() => channels.length === 1)
  assert.equal((await state(page)).channels[0].token, "fresh")
})

test("the recording starts before the token comes, and the channel gets every frame", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => hook.start())
  await page.waitForFunction(() => hook.state === "listening")
  // Half a second of audio while the token is still on its way.
  await page.waitForFunction(() => hook.frames.length >= 5)
  assert.equal((await state(page)).channels.length, 0)
  await page.evaluate(() => answer(0, "t"))
  await page.waitForFunction(() => channels.length === 1)
  await page.evaluate(() => channels[0].joinOk())
  const {channels, frames} = await state(page)
  const audio = channels[0].pushed.filter(p => p.startsWith("audio:"))
  assert.ok(audio.length >= 5)
  assert.deepEqual(audio.slice(0, 5), ["audio:0", "audio:1", "audio:2", "audio:3", "audio:4"])
  assert.ok(frames >= audio.length)
  await page.evaluate(() => hook.cancel())
})

test("a dictation stopped before the channel joins is sent whole once it does", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => hook.start())
  await page.waitForFunction(() => hook.frames && hook.frames.length >= 3)
  await page.evaluate(() => hook.stop("test"))
  // The tail and the worklet's last frame.
  await page.waitForFunction(() => hook.stopSent === true)
  await page.evaluate(() => answer(0, "t"))
  await page.waitForFunction(() => channels.length === 1)
  await page.evaluate(() => channels[0].joinOk())
  const {channels, frames} = await state(page)
  const pushed = channels[0].pushed
  const audio = pushed.filter(p => p.startsWith("audio:"))
  assert.equal(audio.length, frames)
  assert.deepEqual(pushed.slice(audio.length), ["stopping", "stop"])
})

test("a token that never comes fails the dictation that is listening", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => hook.start())
  await page.waitForFunction(() => hook.state === "listening")
  await page.waitForFunction(() => hook.state === "error", null, {timeout: 8_000})
  const {note, channels} = await state(page)
  assert.equal(note, "The connection to the server was lost. Try again.")
  assert.equal(channels.length, 0)
  assert.equal(await page.evaluate(() => hook.stream), null)
})

// Android stays in call mode while the WebView has a microphone open, and
// the volume keys then change the call volume.
for (const [where, agent, after] of [
  ["a browser keeps it, switched off", undefined, {readyState: "live", enabled: false}],
  ["the Android app lets it go", "Mozilla/5.0 (Linux; Android 17; wv) Chrome/140 JosephAndroid/0.6.0", {readyState: "ended", enabled: true}],
])
  test(`the microphone after a dictation: ${where}`, {skip}, async t => {
    const page = await open(t, {agent})
    await page.evaluate(() => hook.start())
    await page.waitForFunction(() => hook.frames && hook.frames.length >= 3)
    const track = await page.evaluate(async () => {
      const [track] = hook.stream.getAudioTracks()
      hook.stop("test")
      for (let i = 0; i < 100 && hook.stream; i++) await new Promise(done => setTimeout(done, 20))
      return {readyState: track.readyState, enabled: track.enabled}
    })
    assert.deepEqual(track, after)
  })
