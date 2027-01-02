// The phone's assistant gesture (assets/js/assist.js) with the real
// Dictation hook, in a real browser that says it is the Android app: what
// the app's screen over the lock screen is told of the words while they
// are spoken, and what becomes of words an earlier gesture left in the
// box. The dictation channel and the app are stand-ins: the test says what
// the server and the app send, and reads what the page told the app. The
// level of each frame from Chromium's fake microphone is replaced with the
// test's: a quiet room and then clear speech, so that the words count as
// the user's.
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
const AGENT = "Mozilla/5.0 (Linux; Android 17; Pixel 8 Pro) Chrome/140 Mobile Safari/537.36 JosephAndroid/0.4.1"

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
      const errors = []
      const channel = {
        join: () => join.push,
        joinOk: reply => join.handlers.ok(reply),
        joinTimeout: () => join.handlers.timeout(),
        on(event, fn) {
          handlers[event] = fn
        },
        says: (event, payload) => handlers[event](payload),
        onError(fn) {
          errors.push(fn)
        },
        // The transport closing under the channel.
        drop: () => errors.forEach(fn => fn()),
        push: () => receiver().push,
        leave() {},
      }
      window.channels.push(channel)
      return channel
    },
  }
}
`

const PAGE = `<!doctype html>
<html><head><style>[data-shown="false"] { visibility: hidden }</style></head><body>
<form id="message-form"><textarea id="message-body"></textarea></form>
<div id="message-dictation" data-box="message-body" data-message="message-note" data-assist="message-assist">
  <button type="button" data-dictation-button>Dictate</button>
  <span data-dictation-status></span>
  <span data-dictation-time></span>
</div>
<div id="message-assist" data-shown="false" inert>
  <p data-assist-words></p>
  <button type="button" data-assist-cancel>Don't send</button>
  <button type="button" data-assist-send>Send now</button>
  <div data-assist-bar></div>
</div>
<p id="message-note" hidden></p>
<script type="module">
  window.channels = []
  window.said = []
  // Every track of the microphone that the page was ever given.
  window.tracks = []
  const media = navigator.mediaDevices
  const ask = media.getUserMedia.bind(media)
  media.getUserMedia = async wanted => {
    const stream = await ask(wanted)
    tracks.push(...stream.getTracks())
    return stream
  }
  window.open_ = () => tracks.filter(track => track.readyState === "live").length
  window.sent = []
  // Connected to the server, unless the test says not.
  window.liveSocket = {isConnected: () => !window.offline}
  // The app says that the phone is open when it is asked just before a send,
  // unless the test has its screen off (asleep).
  const answer = () => fromApp(window.asleep ? {type: "unlock-failed"} : {type: "unlocked", was: "open"})
  window.JosephAndroid = {
    postMessage(text) {
      const message = JSON.parse(text)
      said.push(message)
      if (message.type === "unlock" && window.hook?.proving && !window.mute) queueMicrotask(answer)
    },
  }
  const box = document.getElementById("message-body")
  // As the server does, the form's box is emptied once its message is in.
  document.getElementById("message-form").addEventListener("submit", e => {
    e.preventDefault()
    sent.push(box.value)
    box.value = ""
  })
  // The Composer hook brings the box's text back after a reload.
  box.value = new URLSearchParams(location.search).get("box") || ""
  const {watchAndroid} = await import("/js/android.js")
  watchAndroid()
  const {Dictation} = await import("/js/dictation.js")
  const hook = Object.create(Dictation)
  hook.el = document.getElementById("message-dictation")
  hook.pushEvent = (event, payload, reply) => reply && reply({token: "token"})
  hook.mounted()
  // Each frame's level is the test's.
  window.level = 0.01
  hook.captured = function (frame) {
    if (window.silent) return
    return Dictation.captured.call(this, {...frame, level: window.level})
  }
  window.hook = hook
  window.fromApp = message => window.JosephAndroid.onmessage({data: JSON.stringify(message)})
  window.states = () => said.filter(m => m.type === "assist-state")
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
  const context = await browser.newContext({userAgent: AGENT})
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
  await load(page)
  return page
}

async function load(page, box = "") {
  await page.goto(`${ORIGIN}/?box=${encodeURIComponent(box)}`)
  await page.waitForFunction(() => window.ready)
}

// The gesture comes and the user speaks.
async function gesture(page, message = {type: "assist"}) {
  const before = await page.evaluate(message => {
    said.length = 0
    fromApp(message)
    return channels.length
  }, message)
  await page.waitForFunction(n => channels.length > n - 1 && channels.length > 0 && hook.state === "listening", before)
  await page.evaluate(() => channels.at(-1).joinOk({max_seconds: 120}))
  // The room is heard first, then speech, which is still going at the end.
  await page.waitForTimeout(400)
  await page.evaluate(() => (window.level = 0.5))
  await page.waitForTimeout(700)
}

// A tap on the app's screen stops it, and the server sends the words.
async function finish(page, text, {correcting = false} = {}) {
  await page.evaluate(() => fromApp({type: "assist-stop"}))
  await page.evaluate(() => (window.level = 0.01))
  await page.waitForFunction(() => hook.state === "transcribing")
  await page.evaluate(([text, correcting]) => channels.at(-1).says("final", {text, correcting}), [text, correcting])
}

async function dictate(page, text, options) {
  await gesture(page)
  await finish(page, text, options)
}

const fromApp = (page, message) => page.evaluate(m => fromApp(m), message)
const box = page => page.evaluate(() => document.getElementById("message-body").value)
const last = page => page.evaluate(() => states().at(-1))

test("the app is told the words as they are heard, and none but the gesture's", {skip}, async t => {
  const page = await open(t)
  await page.fill("#message-body", "A secret draft")
  await gesture(page)
  await page.evaluate(() => channels.at(-1).says("interim", {seq: 1, stable: "", tentative: "Remind me"}))
  await page.evaluate(() => channels.at(-1).says("interim", {seq: 2, stable: "Remind me", tentative: "to buy"}))
  // One that comes late is dropped, as it is on the page.
  await page.evaluate(() => channels.at(-1).says("interim", {seq: 1, stable: "", tentative: "Remind"}))
  assert.deepEqual(await page.evaluate(() => states()), [
    {type: "assist-state", state: "listening"},
    {type: "assist-state", state: "listening", text: "Remind me"},
    {type: "assist-state", state: "listening", text: "Remind me to buy"},
  ])
  await page.evaluate(() => fromApp({type: "assist-stop"}))
  await page.waitForFunction(() => hook.state === "transcribing")
  await page.evaluate(() => channels.at(-1).says("interim", {seq: 3, stable: "Remind me to buy", tentative: "milk"}))
  assert.deepEqual(await last(page), {type: "assist-state", state: "transcribing", text: "Remind me to buy milk"})
  await page.evaluate(() => channels.at(-1).says("final", {text: "Remind me to buy milk", correcting: false}))
  assert.deepEqual(await last(page), {type: "assist-state", state: "draft"})
  assert.ok(!JSON.stringify(await page.evaluate(() => said)).includes("secret"))
})

// The dictation's connection goes, and its next join gets no answer: the
// page now says that there is no connection.
async function loseConnection(page) {
  const before = await page.evaluate(() => {
    channels.at(-1).drop()
    return channels.length
  })
  await page.waitForFunction(n => channels.length > n, before)
  await page.evaluate(() => channels.at(-1).joinTimeout())
}

// The connection is back: the page's next try joins.
async function findConnection(page) {
  const before = await page.evaluate(() => {
    hook.retry()
    return channels.length
  })
  await page.waitForFunction(n => channels.length > n, before)
  await page.evaluate(() => channels.at(-1).joinOk({max_seconds: 120}))
}

const note = page =>
  page.evaluate(() => {
    const note = document.getElementById("message-note")
    return note.hidden ? null : note.textContent
  })

test("over the lock screen, a recording that waits for its connection: the app's screen says that it is kept", {skip}, async t => {
  // The app's screen covers the page's notice and its buttons, and showed
  // "Writing it down" for as long as the recording waited.
  const page = await open(t)
  await gesture(page, {type: "assist", locked: true})
  await fromApp(page, {type: "assist-stop"})
  await page.waitForFunction(() => hook.state === "transcribing")
  await loseConnection(page)
  const told = await last(page)
  assert.equal(told.state, "error")
  assert.match(told.text, /^No connection to the server\. Your recording is kept for 5 minutes.*Unlock the phone to try again or to discard it\.$/)
  assert.match(await note(page), /No connection to the server/)

  // The words come when the connection does. They wait in the box, and
  // nothing sends them or asks for an unlock.
  await findConnection(page)
  await page.evaluate(() => channels.at(-1).says("final", {text: "Call the garage", correcting: false}))
  assert.equal(await box(page), "Call the garage")
  assert.equal(await note(page), null)
  assert.equal((await last(page)).state, "error")
  assert.deepEqual(await page.evaluate(() => sent), [])
  assert.equal(await page.evaluate(() => said.some(m => m.type === "unlock")), false)
})

test("the notice that there is no connection is none of the gesture's waits for an unlock", {skip}, async t => {
  // The two shared one flag on the hook. The screen going off then gave up
  // words that were still being recorded, and the notice stayed on the
  // page over the text that came.
  const page = await open(t)
  await gesture(page)
  await loseConnection(page)
  assert.match(await note(page), /No connection to the server/)
  await fromApp(page, {type: "screen-off"})
  await page.waitForFunction(() => hook.state === "transcribing")
  // The app is not told that it is over while the words are still to come.
  assert.notEqual((await last(page)).state, "idle")

  await findConnection(page)
  assert.equal(await note(page), null)
  await page.evaluate(() => channels.at(-1).says("final", {text: "Call the garage", correcting: false}))
  assert.equal(await box(page), "Call the garage")
  assert.equal(await note(page), null)
  // The screen went off, so the words are the user's to send.
  assert.deepEqual(await last(page), {type: "assist-state", state: "idle"})
  assert.deepEqual(await page.evaluate(() => sent), [])
})

test("the app is told that Joseph listens once sound comes in, and only then", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => {
    window.silent = true
    fromApp({type: "assist"})
  })
  await page.waitForFunction(() => channels.length === 1 && hook.state === "listening")
  await page.evaluate(() => channels.at(-1).joinOk({max_seconds: 120}))
  await page.waitForTimeout(300)
  assert.deepEqual(await page.evaluate(() => states()), [])
  await page.evaluate(() => (window.silent = false))
  await page.waitForFunction(() => hook.samples > 0)
  await page.waitForTimeout(200)
  assert.deepEqual(await page.evaluate(() => states()), [{type: "assist-state", state: "listening"}])
})

test("the microphone is let go of as soon as the listening ends", {skip}, async t => {
  await t.test("at a tap on the app's screen, and it stays so when the unlock is refused", async t => {
    const page = await open(t)
    await gesture(page)
    assert.equal(await page.evaluate(() => open_()), 1)
    await finish(page, "Call the garage")
    assert.equal(await page.evaluate(() => open_()), 0)
    await fromApp(page, {type: "unlock-failed"})
    assert.equal((await last(page)).state, "kept")
    assert.equal(await page.evaluate(() => open_()), 0)
  })

  await t.test("when the user pauses", async t => {
    const page = await open(t)
    await gesture(page)
    await page.evaluate(() => (window.level = 0.01))
    await page.waitForFunction(() => hook.state === "transcribing")
    await page.evaluate(() => channels.at(-1).says("final", {text: "Call the garage", correcting: false}))
    assert.equal(await page.evaluate(() => open_()), 0)
  })

  await t.test("when the screen goes off while the user speaks", async t => {
    const page = await open(t)
    await gesture(page)
    await fromApp(page, {type: "screen-off"})
    await page.waitForFunction(() => open_() === 0, null, {timeout: 1_000})
    assert.equal(await page.evaluate(() => hook.state), "transcribing")
  })

  await t.test("when the screen goes off before the microphone has opened", async t => {
    const page = await open(t)
    await page.evaluate(() => {
      fromApp({type: "assist"})
      fromApp({type: "screen-off"})
    })
    await page.waitForFunction(() => tracks.length === 1)
    await page.waitForFunction(() => open_() === 0, null, {timeout: 1_000})
  })
})

test("a second gesture while Joseph listens has the app told so again", {skip}, async t => {
  const page = await open(t)
  await gesture(page)
  await page.evaluate(() => channels.at(-1).says("interim", {seq: 1, stable: "Remind me", tentative: ""}))
  await page.evaluate(() => (said.length = 0))
  await fromApp(page, {type: "assist", locked: true})
  assert.deepEqual(await page.evaluate(() => said), [
    {type: "assist-taken"},
    {type: "assist-state", state: "listening", text: "Remind me"},
  ])
  assert.equal(await page.evaluate(() => channels.length), 1)
  assert.equal(await page.evaluate(() => hook.assisting.locked), true)
})

test("a gesture while the user dictates by the button leaves the app without their words", {skip}, async t => {
  const page = await open(t)
  await page.click("[data-dictation-button]")
  await page.waitForFunction(() => channels.length === 1 && hook.samples > 0)
  await page.evaluate(() => channels[0].joinOk({max_seconds: 120}))
  await page.evaluate(() => channels[0].says("interim", {seq: 1, stable: "Private", tentative: ""}))
  await fromApp(page, {type: "assist", locked: true})
  assert.deepEqual(await page.evaluate(() => states()), [])
})

test("a dictation by the microphone button tells the app no words", {skip}, async t => {
  const page = await open(t)
  await page.click("[data-dictation-button]")
  await page.waitForFunction(() => channels.length === 1 && hook.state === "listening")
  await page.evaluate(() => channels[0].joinOk({max_seconds: 120}))
  await page.evaluate(() => channels[0].says("interim", {seq: 1, stable: "Private", tentative: ""}))
  assert.deepEqual(await page.evaluate(() => states()), [])
})

test("the screen going off while the user speaks gives the words up", {skip}, async t => {
  const page = await open(t)
  await gesture(page)
  await fromApp(page, {type: "screen-off"})
  await finish(page, "Call the garage")
  assert.equal(await box(page), "Call the garage")
  // The app is told no words, and that nothing is going on, so that it
  // leaves the lock screen.
  assert.deepEqual(await last(page), {type: "assist-state", state: "idle"})
  assert.equal(await page.evaluate(() => said.some(m => m.type === "unlock")), false)
  // No unlock counts any more.
  await fromApp(page, {type: "unlocked", was: "locked"})
  assert.equal(await page.evaluate(() => document.getElementById("message-assist").dataset.shown), "false")
  assert.deepEqual(await page.evaluate(() => sent), [])
  // The next gesture starts afresh.
  await dictate(page, "What is the time?")
  assert.equal((await last(page)).state, "sending")
})

// The power button pressed while the words are written down, or a word
// that may not be the user's: neither leaves a page that offers to send.
test("the screen going off as the words are written down gives them up too", {skip}, async t => {
  for (const text of ["Tell Joseph to", "Thank you."]) {
    const page = await open(t)
    await gesture(page)
    await fromApp(page, {type: "assist-stop"})
    await page.waitForFunction(() => hook.state === "transcribing")
    await fromApp(page, {type: "screen-off"})
    await finish(page, text)
    assert.equal(await box(page), text)
    assert.deepEqual(await last(page), {type: "assist-state", state: "idle"})
    await fromApp(page, {type: "unlocked", was: "locked"})
    assert.equal(await page.evaluate(() => hook.countdown ?? null), null)
    assert.deepEqual(await page.evaluate(() => sent), [])
  }
})

test("words a refused gesture left do not make the next one a draft", {skip}, async t => {
  await t.test("after backing out of the unlock", async t => {
    const page = await open(t)
    await dictate(page, "Call the garage")
    await fromApp(page, {type: "unlock-failed"})
    assert.equal(await box(page), "Call the garage")
    await dictate(page, "What is the time?")
    assert.equal(await box(page), "What is the time?")
    assert.deepEqual(await last(page), {type: "assist-state", state: "sending", text: "What is the time?"})
    await fromApp(page, {type: "unlocked", was: "locked"})
    await page.click("[data-assist-send]")
    assert.deepEqual(await page.evaluate(() => sent), ["What is the time?"])
  })

  await t.test("with the first one's prompt still up", async t => {
    const page = await open(t)
    await dictate(page, "The first request")
    await dictate(page, "The second request")
    assert.equal(await box(page), "The second request")
    assert.equal((await last(page)).state, "sending")
  })

  await t.test("after Don't send in the countdown, and a correction before it", async t => {
    const page = await open(t)
    await dictate(page, "Call Zara tomorrow", {correcting: true})
    await fromApp(page, {type: "unlocked", was: "locked"})
    const changes = [{from: "Zara", to: "Sara", at: 5}]
    await page.evaluate(changes => channels.at(-1).says("corrections", {text: "Call Sara tomorrow", changes}), changes)
    assert.equal(await box(page), "Call Sara tomorrow")
    await page.click("[data-assist-cancel]")
    await dictate(page, "What is the time?")
    assert.equal(await box(page), "What is the time?")
    assert.equal((await last(page)).state, "sending")
  })

  await t.test("after words that may not be the user's, and a reload", async t => {
    const page = await open(t)
    await dictate(page, "Thank you.")
    assert.equal((await last(page)).state, "unsure")
    await load(page, "Thank you.")
    await dictate(page, "What is the time?")
    assert.equal(await box(page), "What is the time?")
    assert.equal((await last(page)).state, "sending")
  })
})

test("text the user has a hand in is never cleared by a gesture", {skip}, async t => {
  const kept = async (page, before) => {
    await dictate(page, "And more")
    assert.ok((await box(page)).includes(before), await box(page))
    assert.ok((await box(page)).includes("And more"))
    assert.deepEqual(await last(page), {type: "assist-state", state: "draft"})
  }

  await t.test("left words the user edited", async t => {
    const page = await open(t)
    await dictate(page, "Call the garage")
    await fromApp(page, {type: "unlock-failed"})
    await page.locator("#message-body").press("End")
    await page.keyboard.type(" at ten")
    await kept(page, "Call the garage at ten")
  })

  await t.test("the same words typed after the left ones were sent by hand", async t => {
    const page = await open(t)
    await dictate(page, "Call the garage")
    await fromApp(page, {type: "unlock-failed"})
    await page.evaluate(() => document.getElementById("message-form").requestSubmit())
    assert.deepEqual(await page.evaluate(() => sent), ["Call the garage"])
    await page.locator("#message-body").pressSequentially("Call the garage")
    await kept(page, "Call the garage")
  })

  await t.test("a draft a gesture's words were added to", async t => {
    const page = await open(t)
    await page.fill("#message-body", "Dear Sam,")
    await dictate(page, "thanks for the photos")
    await kept(page, "Dear Sam, thanks for the photos")
  })

  await t.test("left words with files waiting to go with them", async t => {
    const page = await open(t)
    await dictate(page, "Send the photo")
    await fromApp(page, {type: "unlock-failed"})
    await page.evaluate(() => document.getElementById("message-form").toggleAttribute("data-has-attachments", true))
    await kept(page, "Send the photo")
  })

  await t.test("left words with files whose message was never confirmed", async t => {
    const page = await open(t)
    await dictate(page, "Send the photo")
    await fromApp(page, {type: "unlock-failed"})
    await page.evaluate(() => document.getElementById("message-form").toggleAttribute("data-unconfirmed", true))
    await kept(page, "Send the photo")
  })
})
