// The Dictation hook (assets/js/dictation.js) in a real browser, with
// Chromium's fake microphone, a stand-in for LiveView's pushEvent and a
// stand-in for the dictation channel (user_socket.js is served as one).
// It checks what the Pixel test of #223 found: the token's ask, lost with
// a LiveView connection that had died while the phone slept, is asked
// again once LiveView reconnects, and the recording starts before the
// token comes, keeping the first words for the channel. It also checks
// what a lost connection does: the channel that joins again is sent the
// whole recording, and one that stays away fails the dictation, which
// says so.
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

// The dictation channel: it records what the hook pushes, joins when a
// test says so, and lets a test send it the server's messages, drop its
// connection or answer a push. Like Phoenix's, it is one channel for
// every join: the hooks on its join run each time, and its params are
// asked for each time.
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
      const listeners = {}
      const errors = []
      const channel = {
        topic,
        get params() {
          return params()
        },
        pushed: [],
        // The answers each push waits for, by event, oldest first.
        receivers: {},
        left: false,
        join: () => join.push,
        joinOk: () => join.handlers.ok({max_seconds: 120}),
        joinError: reason => join.handlers.error({reason}),
        on(event, fn) {
          listeners[event] = fn
        },
        onError(fn) {
          errors.push(fn)
        },
        // The server's message, and the transport closing under the channel.
        emit: (event, payload) => listeners[event] && listeners[event](payload),
        drop: () => errors.forEach(fn => fn()),
        push(event, payload) {
          channel.pushed.push(event === "audio" ? "audio:" + new DataView(payload).getUint32(0) : event)
          const answer = receiver()
          ;(channel.receivers[event] ||= []).push(answer.handlers)
          return answer.push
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
  // The twenty seconds a dictation waits for its connection are a fifth
  // of one when a test says so.
  const setTimer = window.setTimeout
  window.setTimeout = (fn, ms, ...rest) => setTimer(fn, ms === 20000 && window.shortWait ? 200 : ms, ...rest)
  // A worklet whose loading fails when a test says so.
  const addModule = AudioWorklet.prototype.addModule
  AudioWorklet.prototype.addModule = function (...args) {
    if (!window.holdModule) return addModule.apply(this, args)
    return new Promise((_resolve, reject) => (window.failModule = () => reject(new Error("late"))))
  }
  const dictation = await import("/js/dictation.js")
  const {Dictation} = dictation
  // Whether a reload after an update has to wait (assets/js/app.js).
  window.busy = () => dictation.dictationBusy()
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
    channels: channels.map(c => ({token: c.params.token, again: c.params.again, pushed: c.pushed.slice(), left: c.left})),
    box: document.getElementById("message-body").value,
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

// A dictation that listens on a channel that has joined.
async function listening(page) {
  await page.evaluate(() => hook.start())
  await page.waitForFunction(() => asks.length === 1)
  await page.evaluate(() => answer(0, "t"))
  await page.waitForFunction(() => channels.length === 1 && hook.state === "listening")
  await page.evaluate(() => channels[0].joinOk())
  await page.waitForFunction(() => channels[0].pushed.length >= 3)
}

// What the channel was sent since `from`, and the frames among it.
const sentSince = async (page, from) => {
  const pushed = (await state(page)).channels[0].pushed.slice(from)
  return {pushed, audio: pushed.filter(p => p.startsWith("audio:"))}
}

test("a connection that drops while the user speaks: the channel joins again and gets the recording from its first frame", {skip}, async t => {
  const page = await open(t)
  await listening(page)
  assert.equal((await state(page)).channels[0].again, false)
  const before = await page.evaluate(() => {
    channels[0].drop()
    return {pushed: channels[0].pushed.length, frames: hook.frames.length}
  })
  // The recording goes on with no connection, and nothing is sent.
  await page.waitForFunction(n => hook.frames.length >= n + 3, before.frames)
  let now = await state(page)
  assert.equal(now.state, "listening")
  assert.equal(now.note, null)
  assert.equal(now.channels[0].pushed.length, before.pushed)
  assert.equal(now.channels[0].left, false)

  // Phoenix joins the channel again, which says that it does.
  assert.equal(now.channels[0].again, true)
  await page.evaluate(() => channels[0].joinOk())
  const {audio} = await sentSince(page, before.pushed)
  now = await state(page)
  assert.deepEqual(audio.slice(0, 3), ["audio:0", "audio:1", "audio:2"])
  assert.ok(audio.length >= before.frames + 3)
  assert.equal(now.channels.length, 1)

  // It ends as any other: the stop goes once, after every frame.
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => hook.stopSent === true)
  const sent = await sentSince(page, before.pushed)
  assert.equal(sent.audio.length, (await state(page)).frames)
  assert.deepEqual(sent.pushed.filter(p => !p.startsWith("audio:")), ["stopping", "stop"])
  await page.evaluate(() => channels[0].emit("final", {text: "all of it"}))
  assert.equal((await state(page)).box, "all of it")
  assert.equal((await state(page)).state, "idle")
})

test("a recording that ended while its connection was away is sent whole, with its stop, when the channel joins again", {skip}, async t => {
  const page = await open(t)
  await listening(page)
  const before = await page.evaluate(() => {
    channels[0].drop()
    hook.stop("test")
    return channels[0].pushed.length
  })
  await page.waitForFunction(() => hook.stopSent === true)
  assert.equal((await state(page)).channels[0].pushed.length, before)
  await page.evaluate(() => channels[0].joinOk())
  const {pushed, audio} = await sentSince(page, before)
  assert.equal(audio.length, (await state(page)).frames)
  assert.equal(audio[0], "audio:0")
  assert.deepEqual(pushed.slice(audio.length), ["stopping", "stop"])
  assert.equal((await state(page)).state, "transcribing")
})

test("a connection that drops while the text is awaited: the recording and its stop are sent again, and the first stop's silence ends nothing", {skip}, async t => {
  const page = await open(t)
  await listening(page)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => hook.stopSent === true)
  const before = await page.evaluate(() => {
    channels[0].drop()
    return channels[0].pushed.length
  })
  await page.evaluate(() => channels[0].joinOk())
  const {pushed, audio} = await sentSince(page, before)
  assert.equal(audio.length, (await state(page)).frames)
  assert.deepEqual(pushed.slice(audio.length), ["stopping", "stop"])

  // The stop sent on the connection that dropped gets no answer.
  await page.evaluate(() => channels[0].receivers.stop[0].timeout())
  assert.equal((await state(page)).state, "transcribing")
  await page.evaluate(() => channels[0].emit("final", {text: "said once"}))
  assert.equal((await state(page)).box, "said once")
})

test("a connection that is not back in time fails the dictation, which says so", {skip}, async t => {
  const page = await open(t)
  await listening(page)
  await page.evaluate(() => {
    window.shortWait = true
    channels[0].drop()
  })
  await page.waitForFunction(() => hook.state === "error")
  const {note, channels, frames} = await state(page)
  assert.equal(note, "The connection to the server was lost. Try again.")
  // Nothing of it is left: the channel would join again by itself.
  assert.equal(channels[0].left, true)
  assert.equal(frames, 0)
  assert.equal(await page.evaluate(() => hook.stream), null)
  assert.equal(await page.evaluate(() => busy()), false)
})

test("a connection that drops a second time has the same wait, and the dictation that loses it says so", {skip}, async t => {
  const page = await open(t)
  await listening(page)
  await page.evaluate(() => {
    window.shortWait = true
    channels[0].drop()
    channels[0].joinOk()
  })
  // The first wait ended with the join.
  await new Promise(done => setTimeout(done, 400))
  assert.equal((await state(page)).state, "listening")
  await page.evaluate(() => channels[0].drop())
  await page.waitForFunction(() => hook.state === "error")
  assert.equal((await state(page)).note, "The connection to the server was lost. Try again.")
})

for (const [why, reason, notice] of [
  ["the device has another dictation open", "busy", "Another dictation is open on this device."],
  ["its token is too old", "unauthorised", "The connection to the server was lost. Try again."],
])
  test(`a recording refused when it joins again ends with a notice: ${why}`, {skip}, async t => {
    const page = await open(t)
    await listening(page)
    await page.evaluate(reason => {
      channels[0].drop()
      channels[0].joinError(reason)
    }, reason)
    const {state: now, note, channels} = await state(page)
    assert.equal(now, "error")
    assert.equal(note, notice)
    assert.equal(channels[0].left, true)
  })

test("a channel kept for the corrections that loses its connection is left, and joins no more", {skip}, async t => {
  const page = await open(t)
  await listening(page)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => hook.stopSent === true)
  await page.evaluate(() => channels[0].emit("final", {text: "kept", correcting: true}))
  assert.equal((await state(page)).channels[0].left, false)
  await page.evaluate(() => channels[0].drop())
  const now = await state(page)
  assert.equal(now.channels[0].left, true)
  assert.equal(now.state, "idle")
  assert.equal(now.box, "kept")
})

test("a reload after an update waits for a dictation in hand, and no longer", {skip}, async t => {
  const page = await open(t)
  assert.equal(await page.evaluate(() => busy()), false)
  await listening(page)
  assert.equal(await page.evaluate(() => busy()), true)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => hook.stopSent === true)
  assert.equal(await page.evaluate(() => busy()), true)
  await page.evaluate(() => channels[0].emit("final", {text: "done"}))
  assert.equal(await page.evaluate(() => busy()), false)
})

test("a start that was cancelled and fails afterwards leaves the next recording's microphone alone", {skip}, async t => {
  const page = await open(t)
  // The microphone is open and the worklet still loads when the user cancels.
  await page.evaluate(() => {
    window.holdModule = true
    hook.start()
  })
  await page.waitForFunction(() => hook.stream && window.failModule)
  await page.evaluate(() => {
    hook.cancel()
    window.holdModule = false
    hook.start()
  })
  // The next recording has the microphone the first one opened.
  await page.waitForFunction(() => hook.state === "listening" && hook.frames.length >= 3)
  const track = await page.evaluate(async () => {
    const [track] = hook.stream.getAudioTracks()
    window.failModule()
    await new Promise(done => setTimeout(done, 100))
    return track.readyState
  })
  assert.equal(track, "live")
  const now = await state(page)
  assert.equal(now.state, "listening")
  assert.equal(now.note, null)
  await page.evaluate(() => hook.cancel())
})

test("a start that was cancelled and fails at once leaves the next recording's token alone", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => {
    window.holdModule = true
    hook.start()
  })
  await page.waitForFunction(() => hook.stream && window.failModule)
  // The first start fails before the second has its microphone.
  await page.evaluate(() => {
    hook.cancel()
    window.holdModule = false
    hook.start()
    window.failModule()
  })
  await page.waitForFunction(() => hook.state === "listening")
  assert.deepEqual((await state(page)).asks, ["dictation_token", "dictation_token"])
  await page.evaluate(() => answer(1, "second"))
  await page.waitForFunction(() => channels.length === 1)
  assert.equal((await state(page)).channels[0].token, "second")
  await page.evaluate(() => hook.cancel())
  assert.equal(await page.evaluate(() => busy()), false)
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
