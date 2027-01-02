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

// The dictation channel: it records what the hook pushes, joins when a
// test says so, and lets a test send it the server's messages, drop its
// connection or leave a push unanswered.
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
        params: params(),
        pushed: [],
        receivers: {},
        left: false,
        join: () => join.push,
        joinOk: () => join.handlers.ok({max_seconds: 120}),
        joinTimeout: () => join.handlers.timeout(),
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
          channel.receivers[event] = answer.handlers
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
<div id="copy-toast" role="status"></div>
<script type="module">
  window.channels = []
  // Each ask for a token, with the function that answers it.
  window.asks = []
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
    channels: channels.map(c => ({
      topic: c.topic,
      token: c.params.token,
      age: c.params.age,
      pushed: c.pushed.slice(),
      left: c.left,
    })),
    note: document.getElementById("message-note").hidden ? null : document.getElementById("message-note").textContent,
    toast: document.getElementById("copy-toast").textContent,
    box: document.getElementById("message-body").value,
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

// A dictation whose channel has joined and has audio on it.
async function recording(page) {
  await page.evaluate(() => hook.start())
  await page.waitForFunction(() => asks.length === 1)
  await page.evaluate(() => answer(0, "first"))
  await page.waitForFunction(() => channels.length === 1)
  await page.evaluate(() => channels[0].joinOk())
  await page.waitForFunction(() => channels[0].pushed.length >= 3)
}

// The page's next try: a new token and a new channel, which joins.
async function rejoin(page, n, token) {
  await page.waitForFunction(count => asks.length === count + 1, n)
  await page.evaluate(([i, key]) => answer(i, key), [n, token])
  await page.waitForFunction(count => channels.length === count + 1, n)
  await page.evaluate(i => channels[i].joinOk(), n)
}

const audioOf = channel => channel.pushed.filter(p => p.startsWith("audio:"))
const numbered = count => Array.from({length: count}, (_, i) => `audio:${i}`)

test("a connection that drops while recording: the recording goes on and is sent again, and the text comes once", {skip}, async t => {
  // The server's half of a dictation dies with its connection, and the
  // audio it held with it. The page failed the dictation and cleared its
  // own copy, so what had been said was gone.
  const page = await open(t)
  await recording(page)
  await page.evaluate(() => channels[0].drop())
  assert.equal((await state(page)).state, "listening")
  assert.equal((await state(page)).note, null)

  await rejoin(page, 1, "second")
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => channels[1].pushed.includes("stop"))
  const {channels, frames} = await state(page)
  assert.equal(channels[0].left, true)
  assert.equal(channels[1].token, "second")
  // The server is told which recording this is and how long ago it began:
  // that much audio may come at once, and a newer dictation is left alone.
  assert.equal(channels[1].topic, channels[0].topic)
  assert.ok(channels[1].age >= 300 && channels[1].age < 60_000)
  assert.ok(channels[1].age > channels[0].age)
  // Every frame from the first, in order, and then the stop. The worklet's
  // last frame comes after the server is told that the recording is ending.
  assert.deepEqual(audioOf(channels[1]), numbered(frames))
  assert.equal(channels[1].pushed.filter(p => p === "stopping").length, 1)
  assert.equal(channels[1].pushed.at(-1), "stop")
  assert.equal(channels[1].pushed.length, frames + 2)

  // What the channel that dropped still says is not this dictation's.
  await page.evaluate(() => {
    channels[0].emit("final", {text: "old words"})
    channels[0].emit("error", {reason: "replaced"})
    channels[1].emit("final", {text: "hello there"})
  })
  const after = await state(page)
  assert.equal(after.box, "hello there")
  assert.equal(after.state, "idle")
  // The audio is let go of once the text is here.
  assert.equal(after.frames, 0)
  assert.equal(after.note, null)
})

test("a connection that drops after the stop, before the text: the recording is sent again", {skip}, async t => {
  const page = await open(t)
  await recording(page)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => channels[0].pushed.includes("stop"))
  const sent = audioOf((await state(page)).channels[0]).length
  await page.evaluate(() => channels[0].drop())
  assert.equal((await state(page)).state, "transcribing")

  await rejoin(page, 1, "second")
  const {channels, frames} = await state(page)
  assert.equal(frames, sent)
  assert.deepEqual(channels[1].pushed, [...numbered(sent), "stopping", "stop"])

  await page.evaluate(() => channels[1].emit("final", {text: "said once"}))
  const after = await state(page)
  assert.equal(after.box, "said once")
  assert.equal(after.frames, 0)
})

test("a stop that gets no answer is a lost connection too", {skip}, async t => {
  const page = await open(t)
  await recording(page)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => channels[0].pushed.includes("stop"))
  await page.evaluate(() => channels[0].receivers.stop.timeout())
  assert.equal((await state(page)).state, "transcribing")
  await rejoin(page, 1, "second")
  await page.evaluate(() => channels[1].emit("final", {text: "still here"}))
  assert.equal((await state(page)).box, "still here")
})

test("a connection that stays away: the recording is kept, the page says so, and it can be tried again or discarded", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => hook.start())
  await page.waitForFunction(() => hook.state === "listening")
  // No token comes. The recording goes on, and the page says why no text
  // will come yet.
  await page.waitForFunction(() => !document.getElementById("message-note").hidden, null, {timeout: 8_000})
  assert.equal((await state(page)).state, "listening")
  assert.match((await state(page)).note, /No connection to the server/)
  assert.equal(await page.evaluate(() => busy()), true)

  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => hook.stopSent === true)
  const kept = await state(page)
  assert.equal(kept.state, "transcribing")
  assert.ok(kept.frames >= 3)
  assert.equal(kept.channels.length, 0)
  await page.waitForSelector("#message-note [data-dictation-retry]")

  // "Try again" asks at once, without waiting for the next try.
  const asked = (await state(page)).asks.length
  await page.click("#message-note [data-dictation-retry]")
  assert.equal((await state(page)).asks.length, asked + 1)

  await page.click("#message-note [data-dictation-discard]")
  const after = await state(page)
  assert.equal(after.state, "idle")
  assert.equal(after.frames, 0)
  assert.equal(after.note, null)
  assert.equal(await page.evaluate(() => hook.stream), null)
  assert.equal(await page.evaluate(() => busy()), false)
  // Nothing tries again for a recording that is gone.
  await page.waitForTimeout(2_500)
  assert.equal((await state(page)).asks.length, asked + 1)
})

test("a recording that waits for the connection is sent when the LiveView comes back, and dropped after five minutes", {skip}, async t => {
  const page = await open(t)
  await recording(page)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => channels[0].pushed.includes("stop"))
  // The next join never answers.
  await page.evaluate(() => channels[0].drop())
  await page.waitForFunction(() => asks.length === 2)
  await page.evaluate(() => answer(1, "second"))
  await page.waitForFunction(() => channels.length === 2)
  await page.evaluate(() => channels[1].joinTimeout())
  assert.match((await state(page)).note, /No connection to the server/)

  // The LiveView reconnects: the page tries at once.
  const asked = (await state(page)).asks.length
  await page.evaluate(() => hook.reconnected())
  assert.equal((await state(page)).asks.length, asked + 1)

  // Six minutes on, the recording is not kept any longer.
  await page.evaluate(() => {
    const now = Date.now
    Date.now = () => now() + 6 * 60_000
  })
  await page.click("#message-note [data-dictation-retry]")
  const after = await state(page)
  assert.equal(after.state, "error")
  assert.equal(after.frames, 0)
  assert.match(after.note, /did not come back/)
  assert.equal(await page.evaluate(() => busy()), false)
})

test("a dictation that another one replaced is not sent again", {skip}, async t => {
  // One dictation for a device: two pages that each sent theirs again
  // would take it from each other without end.
  const page = await open(t)
  await recording(page)
  await page.evaluate(() => channels[0].emit("error", {reason: "replaced"}))
  const after = await state(page)
  assert.equal(after.state, "error")
  assert.equal(after.note, "A newer dictation on this device took over from this one.")
  assert.equal(after.frames, 0)
  await page.waitForTimeout(1_500)
  assert.equal((await state(page)).asks.length, 1)
})

test("a dictation cancelled while the connection is away stays cancelled", {skip}, async t => {
  await t.test("before the page tries again", async t => {
    const page = await open(t)
    await recording(page)
    await page.evaluate(() => channels[0].drop())
    // The recording goes on, and the page is about to try again.
    assert.equal((await state(page)).state, "listening")
    assert.equal(await page.evaluate(() => busy()), true)
    await page.evaluate(() => hook.cancel("Dictation cancelled"))
    const after = await state(page)
    assert.equal(after.state, "idle")
    assert.equal(after.frames, 0)
    await page.waitForTimeout(1_500)
    assert.equal((await state(page)).asks.length, 1)
    assert.equal((await state(page)).channels.length, 1)
  })

  await t.test("while the page waits for the token of its next try", async t => {
    const page = await open(t)
    await recording(page)
    await page.evaluate(() => channels[0].drop())
    await page.waitForFunction(() => asks.length === 2)
    await page.evaluate(() => hook.cancel("Dictation cancelled"))
    // The token comes after all: nothing joins with it.
    await page.evaluate(() => answer(1, "late"))
    await page.waitForTimeout(300)
    const after = await state(page)
    assert.equal(after.state, "idle")
    assert.equal(after.channels.length, 1)
    assert.equal(await page.evaluate(() => busy()), false)
  })
})

test("a start that fails late, after it was cancelled, leaves the next dictation its token", {skip}, async t => {
  // The first start's audio code is still loading when the user cancels
  // it and starts again. Its load then fails. It dropped whichever ask
  // for a token was open, which was the second start's: that one then
  // never joined, and never gave up either.
  const page = await open(t)
  await page.evaluate(() => {
    const real = AudioWorklet.prototype.addModule
    AudioWorklet.prototype.addModule = function () {
      AudioWorklet.prototype.addModule = real
      return new Promise((_resolve, reject) => (window.failLoad = () => reject(new Error("load"))))
    }
    hook.start()
  })
  await page.waitForFunction(() => window.failLoad)
  await page.evaluate(() => hook.cancel())
  await page.evaluate(() => hook.start())
  await page.waitForFunction(() => hook.state === "listening" && asks.length === 2)
  await page.evaluate(() => failLoad())
  await page.waitForTimeout(100)
  assert.equal((await state(page)).state, "listening")
  await page.evaluate(() => answer(1, "second"))
  await page.waitForFunction(() => channels.length === 1)
  await page.evaluate(() => channels[0].joinOk())
  await page.waitForFunction(() => channels[0].pushed.length >= 3)
  assert.equal((await state(page)).channels[0].token, "second")
  await page.evaluate(() => hook.cancel())
})

test("a recording that has waited its five minutes does not join with a token that comes late", {skip}, async t => {
  // It would take the device's dictation from a newer one in another tab.
  const page = await open(t)
  await recording(page)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => channels[0].pushed.includes("stop"))
  await page.evaluate(() => channels[0].drop())
  await page.waitForFunction(() => asks.length === 2)
  await page.evaluate(() => {
    const now = Date.now
    Date.now = () => now() + 6 * 60_000
    answer(1, "late")
  })
  await page.waitForFunction(() => hook.state === "error")
  const after = await state(page)
  assert.equal(after.channels.length, 1)
  assert.match(after.note, /did not come back/)
  assert.equal(after.frames, 0)
})

test("a dictation socket that keeps failing, though tokens come: the page says so and offers to try again or discard", {skip}, async t => {
  const page = await open(t)
  await recording(page)
  // One loss is put right without a word.
  await page.evaluate(() => channels[0].drop())
  assert.equal((await state(page)).note, null)
  await page.waitForFunction(() => asks.length === 2)
  await page.evaluate(() => answer(1, "second"))
  await page.waitForFunction(() => channels.length === 2)
  // The next try fails at once too, with no wait that could be noticed.
  await page.evaluate(() => channels[1].drop())
  assert.match((await state(page)).note, /No connection to the server/)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForSelector("#message-note [data-dictation-retry]")
  await page.waitForSelector("#message-note [data-dictation-discard]")

  // A join puts it right again, and the notice goes.
  const asked = (await state(page)).asks.length
  await page.click("#message-note [data-dictation-retry]")
  await rejoin(page, asked, "third")
  assert.equal((await state(page)).note, null)
  await page.evaluate(() => channels.at(-1).emit("final", {text: "through at last"}))
  assert.equal((await state(page)).box, "through at last")
})

test("a recording whose audio stops coming ends by the clock, and lets the microphone go", {skip}, async t => {
  // The length is counted in the audio that came. With the audio stalled
  // and no server to end it, the recording held the microphone and the
  // screen without end.
  const page = await open(t)
  await page.evaluate(() => {
    hook.el.dataset.maxSeconds = "8"
    hook.start()
  })
  // Past the one look at whether the audio started.
  await page.waitForFunction(
    () => hook.state === "listening" && hook.frames.length >= 3 && performance.now() - hook.startedAt > 1_700,
  )
  await page.evaluate(() => hook.context.suspend())
  const held = (await state(page)).frames
  await page.waitForFunction(() => hook.state === "transcribing" && hook.stopSent, null, {timeout: 20_000})
  const after = await state(page)
  assert.ok(after.frames <= held + 2, "the recording ended by the clock, not by its length")
  assert.equal(await page.evaluate(() => hook.stream), null)
  assert.ok(await page.evaluate(() => hook.trace.some(entry => entry.startsWith("stop-clock@"))))
  await page.evaluate(() => hook.cancel())
})

test("a message box that goes while it holds a recording says that the recording is gone", {skip}, async t => {
  // A task that ends takes its message box with it.
  const page = await open(t)
  await recording(page)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => channels[0].pushed.includes("stop"))
  await page.evaluate(() => channels[0].drop())
  await page.evaluate(() => hook.destroyed())
  const after = await state(page)
  assert.match(after.toast, /dictation was discarded/)
  assert.equal(after.frames, 0)
  assert.equal(await page.evaluate(() => busy()), false)

  // One that holds none says nothing.
  const quiet = await open(t)
  await quiet.evaluate(() => hook.destroyed())
  assert.equal((await state(quiet)).toast, "")
})

test("a reload after an update waits for a dictation from the button, until its text is in the box", {skip}, async t => {
  const page = await open(t)
  assert.equal(await page.evaluate(() => busy()), false)
  await recording(page)
  assert.equal(await page.evaluate(() => busy()), true)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => channels[0].pushed.includes("stop"))
  assert.equal(await page.evaluate(() => busy()), true)
  await page.evaluate(() => channels[0].emit("final", {text: "kept by the box"}))
  assert.equal(await page.evaluate(() => busy()), false)
})

test("a channel kept for the corrections is left when its connection drops", {skip}, async t => {
  // It would join again by itself, as a new dictation of the device, and
  // take the place of the one the user makes next.
  const page = await open(t)
  await recording(page)
  await page.evaluate(() => hook.stop("test"))
  await page.waitForFunction(() => channels[0].pushed.includes("stop"))
  await page.evaluate(() => channels[0].emit("final", {text: "some words", correcting: true}))
  assert.equal((await state(page)).channels[0].left, false)
  await page.evaluate(() => channels[0].drop())
  const after = await state(page)
  assert.equal(after.channels[0].left, true)
  assert.equal(after.state, "idle")
  assert.equal(after.box, "some words")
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
