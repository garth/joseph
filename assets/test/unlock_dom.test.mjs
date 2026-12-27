// Proof of unlock for the assistant gesture's send (assets/js/assist.js
// and the Dictation hook, Joseph.Phone.Unlock on the server), in a real
// browser that says it is the Android app. The dictation channel and the
// app are stand-ins: the test says what the server and the app send, and
// reads what the page told the app and what the form held when it was
// submitted. The level of each frame from Chromium's fake microphone is
// replaced with the test's, as in quick_dom.test.mjs.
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
const agent = version =>
  `Mozilla/5.0 (Linux; Android 17; Pixel 8 Pro) Chrome/140 Mobile Safari/537.36 JosephAndroid/${version}`

// The dictation channel: it records what the hook pushes, joins when a
// test says so, hands the hook what the test says the server sent and
// answers a push when told to.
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
      const replies = {}
      const channel = {
        params: params(),
        pushed: [],
        left: false,
        join: () => join.push,
        joinOk: reply => join.handlers.ok(reply),
        on(event, fn) {
          handlers[event] = fn
        },
        says: (event, payload) => handlers[event](payload),
        answers: (event, status, payload) => replies[event][status](payload),
        onError() {},
        push(event, payload, timeout) {
          if (event !== "audio") channel.pushed.push({event, payload, timeout})
          const made = receiver()
          replies[event] = made.handlers
          return made.push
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
<html><head><style>[data-shown="false"] { visibility: hidden }</style></head><body>
<form id="message-form">
  <textarea id="message-body" name="message[body]"></textarea>
  <input type="hidden" id="message-assist-mark" name="message[assist]" value="" data-assist-mark>
  <input type="hidden" id="message-assist-lock" name="message[assist_lock]" value="" data-assist-lock>
</form>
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
  window.sent = []
  window.locks = []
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
  // What the form holds at the moment it is submitted, as LiveView reads it.
  document.getElementById("message-form").addEventListener("submit", e => {
    e.preventDefault()
    const data = new FormData(e.target)
    sent.push({body: data.get("message[body]"), assist: data.get("message[assist]")})
    locks.push(data.get("message[assist_lock]"))
  })
  const {watchAndroid} = await import("/js/android.js")
  watchAndroid()
  const {Dictation} = await import("/js/dictation.js")
  const hook = Object.create(Dictation)
  hook.el = document.getElementById("message-dictation")
  hook.pushEvent = (event, payload, reply) => reply({token: "token"})
  hook.mounted()
  // Each frame's level is the test's.
  window.level = 0.01
  hook.captured = function (frame) {
    return Dictation.captured.call(this, {...frame, level: window.level})
  }
  window.hook = hook
  window.fromApp = message => window.JosephAndroid.onmessage({data: JSON.stringify(message)})
  window.states = () => said.filter(m => m.type === "assist-state" && !["listening", "transcribing"].includes(m.state))
  window.told = type => said.filter(m => m.type === type)
  window.pushed = name => channels.at(-1).pushed.filter(p => p.event === name)
  window.box = () => document.getElementById("message-body").value
  window.mark = () => document.getElementById("message-assist-mark").value
  window.note = () => {
    const note = document.getElementById("message-note")
    return note.hidden ? null : note.textContent
  }
  window.type = text => {
    const box = document.getElementById("message-body")
    box.value = text
    box.dispatchEvent(new Event("input", {bubbles: true}))
  }
  window.ready = true
</script>
</body></html>`

async function open(t, {version = "0.5.0"} = {}) {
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
  const context = await browser.newContext({userAgent: agent(version)})
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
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
  await page.waitForFunction(() => window.ready).catch(error => {
    throw new Error(`the page did not load: ${errors.join("; ") || error.message}`)
  })
  return page
}

// The gesture comes, the dictation's channel joins, the app's screen is
// tapped to stop it, and the server sends the words it wrote down, with
// `proof` when it asks for one.
async function dictate(page, text, {locked = true, proof = "nonce-1", correcting = false} = {}) {
  await page.evaluate(() => (said.length = 0))
  const before = await page.evaluate(() => channels.length)
  await page.evaluate(locked => fromApp({type: "assist", locked}), locked)
  await page.waitForFunction(n => channels.length === n + 1 && hook.state === "listening", before)
  await page.evaluate(() => channels.at(-1).joinOk({max_seconds: 120, turn: false, quick: false}))
  // The room is heard first, then speech, which is still going at the tap.
  await page.waitForTimeout(400)
  await page.evaluate(() => (window.level = 0.5))
  await page.waitForTimeout(700)
  await page.evaluate(() => fromApp({type: "assist-stop"}))
  await page.evaluate(() => (window.level = 0.01))
  await page.waitForFunction(() => hook.state === "transcribing")
  const final = proof === null ? {text, correcting} : {text, correcting, proof}
  await page.evaluate(final => channels.at(-1).says("final", final), final)
}

const fromApp = (page, message) => page.evaluate(m => fromApp(m), message)
const told = (page, type) => page.evaluate(type => told(type), type)
const sent = page => page.evaluate(() => sent)
const lastState = async page => (await page.evaluate(() => states())).at(-1)
const tick = page => page.evaluate(() => new Promise(resolve => setTimeout(resolve, 20)))

// The dictation over the lock screen, the user's unlock and the countdown
// after it, which the test ends with "Send now".
async function unlockAfter(page, text, options) {
  await dictate(page, text, options)
  assert.equal((await told(page, "unlock")).length, 1)
  await fromApp(page, {type: "unlocked", was: "locked"})
  await tick(page)
  assert.deepEqual(await told(page, "unlock-proof"), [], "asked for a proof before the countdown was over")
  await page.click("[data-assist-send]")
}

test("the gesture's dictation tells the server that it is the gesture's", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "Send the report")
  assert.equal(await page.evaluate(() => channels.at(-1).params.assist), true)

  await t.test("and one the user starts does not", async () => {
    await fromApp(page, {type: "assist-discard"})
    const before = await page.evaluate(() => channels.length)
    await page.click("[data-dictation-button]")
    await page.waitForFunction(n => channels.length === n + 1, before)
    assert.equal(await page.evaluate(() => channels.at(-1).params.assist), false)
  })
})

test("after the unlock the app signs the nonce and the words, and they go with its signature", {skip}, async t => {
  const page = await open(t)
  await unlockAfter(page, "Send the report")

  // Nothing is sent until the app has answered.
  const [asked] = await told(page, "unlock-proof")
  assert.equal(asked.nonce, "nonce-1")
  assert.equal(asked.text, "Send the report")
  assert.deepEqual(await sent(page), [])

  await fromApp(page, {type: "unlock-proof", id: asked.id, origin: "https://joseph.example", signature: "c2ln"})
  await tick(page)

  const [message] = await sent(page)
  assert.equal(message.body, "Send the report")
  assert.deepEqual(JSON.parse(message.assist), {
    nonce: "nonce-1",
    origin: "https://joseph.example",
    signature: "c2ln",
  })
  assert.equal((await lastState(page)).state, "sent")
  // The mark was for that send alone.
  assert.equal(await page.evaluate(() => mark()), "")

  await t.test("a second answer from the app sends nothing more", async () => {
    await fromApp(page, {type: "unlock-proof", id: asked.id, origin: "https://joseph.example", signature: "c2ln"})
    await tick(page)
    assert.equal((await sent(page)).length, 1)
  })
})

test("when the app cannot sign, the words stay in the box, unsent", {skip}, async t => {
  const page = await open(t)
  await unlockAfter(page, "Send the report")
  const [asked] = await told(page, "unlock-proof")

  await fromApp(page, {type: "unlock-proof", id: asked.id, failed: true})
  await tick(page)

  assert.deepEqual(await sent(page), [])
  assert.equal(await page.evaluate(() => box()), "Send the report")
  assert.equal((await lastState(page)).state, "kept")
  assert.equal(await page.evaluate(() => note()), "Not sent: the phone did not show that it was unlocked")
  assert.equal(await page.evaluate(() => mark()), "")
})

test("an answer with no signature, or to another question, proves nothing", {skip}, async t => {
  const page = await open(t)
  await unlockAfter(page, "Send the report")
  const [asked] = await told(page, "unlock-proof")

  // Not this question's.
  await fromApp(page, {type: "unlock-proof", id: asked.id + 7, origin: "https://joseph.example", signature: "c2ln"})
  await tick(page)
  assert.deepEqual(await sent(page), [])

  await fromApp(page, {type: "unlock-proof", id: asked.id, origin: "https://joseph.example"})
  await tick(page)
  assert.deepEqual(await sent(page), [])
  assert.equal((await lastState(page)).state, "kept")
})

test("an app that does not answer in time sends nothing", {skip}, async t => {
  const page = await open(t)
  await unlockAfter(page, "Send the report")
  assert.equal((await told(page, "unlock-proof")).length, 1)

  await page.waitForFunction(() => states().at(-1).state === "kept", null, {timeout: 8_000})
  assert.deepEqual(await sent(page), [])
  assert.equal(await page.evaluate(() => box()), "Send the report")
})

test("with no nonce from the server the app says that the phone is open, and the send is marked as the gesture's", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => (window.mute = true))
  await unlockAfter(page, "Send the report", {proof: null})

  assert.deepEqual(await told(page, "unlock-proof"), [])
  assert.equal((await told(page, "unlock")).length, 2)
  assert.deepEqual(await sent(page), [])
  await fromApp(page, {type: "unlocked", was: "open"})
  await tick(page)
  assert.deepEqual(await sent(page), [{body: "Send the report", assist: "1"}])
  assert.equal(await page.evaluate(() => mark()), "")
})

const locks = async page => (await page.evaluate(() => locks)).map(lock => JSON.parse(lock))
const lockField = page => page.evaluate(() => document.getElementById("message-assist-lock").value)

test("the send carries what the app said of the lock, at the gesture and at the unlock", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => (window.mute = true))
  await unlockAfter(page, "Send the report", {proof: null})
  // Asked once more as it goes, the app can only say "open", which is not
  // what let the words go.
  await fromApp(page, {type: "unlocked", was: "open"})
  await tick(page)
  assert.deepEqual(await locks(page), [{locked: true, was: "locked"}])
  assert.equal(await lockField(page), "")

  await t.test("and the next gesture's carries its own", async () => {
    // The composer empties the box once a message has gone.
    await page.evaluate(() => type(""))
    await dictate(page, "Send another", {locked: false, proof: null})
    await fromApp(page, {type: "unlocked", was: "open"})
    await page.click("[data-assist-send]")
    await fromApp(page, {type: "unlocked", was: "open"})
    await tick(page)
    assert.deepEqual((await locks(page)).at(-1), {locked: false, was: "open"})
  })
})

test("an app too old to say leaves the lock unsaid", {skip}, async t => {
  const page = await open(t)
  // `locked` left out of the app's "assist".
  await dictate(page, "Send the report", {locked: null, proof: null})
  await fromApp(page, {type: "unlocked"})
  await page.click("[data-assist-send]")
  await fromApp(page, {type: "unlocked"})
  await tick(page)
  assert.deepEqual(await locks(page), [{locked: null}])
})

test("with no nonce, a phone whose screen is off sends nothing", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => (window.asleep = true))
  await unlockAfter(page, "Send the report", {proof: null})
  await tick(page)

  assert.deepEqual(await sent(page), [])
  assert.equal((await lastState(page)).state, "kept")
  assert.equal(await page.evaluate(() => box()), "Send the report")
  // A later unlock for some other reason sends nothing either.
  await fromApp(page, {type: "unlocked", was: "locked"})
  await tick(page)
  assert.deepEqual(await sent(page), [])
})

test("with no connection to the server the words are kept, and the app is not told that they went", {skip}, async t => {
  for (const when of ["before the app signs", "while the app signs"]) {
    const page = await open(t)
    const offline = () => page.evaluate(() => (window.offline = true))
    await dictate(page, "Send the report")
    await fromApp(page, {type: "unlocked", was: "locked"})
    await tick(page)
    if (when === "before the app signs") await offline()
    await page.click("[data-assist-send]")
    const [asked] = await told(page, "unlock-proof")
    if (asked) {
      await offline()
      await fromApp(page, {type: "unlock-proof", id: asked.id, origin: "https://joseph.example", signature: "c2ln"})
    }
    await tick(page)
    assert.deepEqual(await sent(page), [], when)
    assert.equal((await lastState(page)).state, "kept", when)
    assert.equal(await page.evaluate(() => box()), "Send the report", when)
  }
})

test("a correction that changes the words meanwhile has the new words signed", {skip}, async t => {
  const page = await open(t)
  await unlockAfter(page, "check the live view page", {correcting: true})
  const [first] = await told(page, "unlock-proof")
  assert.equal(first.text, "check the live view page")

  await page.evaluate(() =>
    channels.at(-1).says("corrections", {
      text: "check the LiveView page",
      changes: [{from: "live view", to: "LiveView", at: 10, by: "matcher"}],
    }),
  )
  assert.equal(await page.evaluate(() => box()), "check the LiveView page")

  // The signature over the old words is not sent with the new ones.
  await fromApp(page, {type: "unlock-proof", id: first.id, origin: "https://joseph.example", signature: "b2xk"})
  await tick(page)
  assert.deepEqual(await sent(page), [])

  const [, second] = await told(page, "unlock-proof")
  assert.equal(second.text, "check the LiveView page")
  assert.equal(second.nonce, "nonce-1")
  assert.notEqual(second.id, first.id)

  await fromApp(page, {type: "unlock-proof", id: second.id, origin: "https://joseph.example", signature: "bmV3"})
  await tick(page)
  const [message] = await sent(page)
  assert.equal(message.body, "check the LiveView page")
  assert.equal(JSON.parse(message.assist).signature, "bmV3")
})

test("typing while the app signs keeps the words", {skip}, async t => {
  const page = await open(t)
  await unlockAfter(page, "Send the report")
  const [asked] = await told(page, "unlock-proof")

  await page.evaluate(() => type("Send the report to nobody"))
  await fromApp(page, {type: "unlock-proof", id: asked.id, origin: "https://joseph.example", signature: "c2ln"})
  await tick(page)

  assert.deepEqual(await sent(page), [])
  assert.equal((await lastState(page)).state, "kept")
  assert.equal(await page.evaluate(() => box()), "Send the report to nobody")
})

test("the screen going off while the app signs gives the words up", {skip}, async t => {
  const page = await open(t)
  await unlockAfter(page, "Send the report")
  const [asked] = await told(page, "unlock-proof")

  await fromApp(page, {type: "screen-off"})
  assert.equal((await lastState(page)).state, "idle")
  await fromApp(page, {type: "unlock-proof", id: asked.id, origin: "https://joseph.example", signature: "c2ln"})
  await tick(page)

  assert.deepEqual(await sent(page), [])
  assert.equal(await page.evaluate(() => box()), "Send the report")
})

test("Don't send still stops the words while the app signs", {skip}, async t => {
  const page = await open(t)
  await unlockAfter(page, "Send the report")
  const [asked] = await told(page, "unlock-proof")

  // The box stays until the form has gone, and "Send now" asks no more.
  await page.click("[data-assist-send]")
  assert.equal((await told(page, "unlock-proof")).length, 1)
  await page.click("[data-assist-cancel]")
  assert.equal((await lastState(page)).state, "kept")
  await fromApp(page, {type: "unlock-proof", id: asked.id, origin: "https://joseph.example", signature: "c2ln"})
  await tick(page)

  assert.deepEqual(await sent(page), [])
  assert.equal(await page.evaluate(() => box()), "Send the report")
})

test("a new gesture drops the proof that was being waited for", {skip}, async t => {
  const page = await open(t)
  await unlockAfter(page, "Send the report")
  const [asked] = await told(page, "unlock-proof")

  await page.evaluate(() => fromApp({type: "assist", locked: true}))
  await page.waitForFunction(() => hook.state === "listening")
  await fromApp(page, {type: "unlock-proof", id: asked.id, origin: "https://joseph.example", signature: "c2ln"})
  await tick(page)

  assert.deepEqual(await sent(page), [])
})

test("with the phone open the countdown's send carries the proof too", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "Send the report", {locked: false})
  await fromApp(page, {type: "unlocked", was: "open"})
  await tick(page)
  assert.deepEqual(await told(page, "unlock-proof"), [])

  await page.click("[data-assist-send]")
  const [asked] = await told(page, "unlock-proof")
  assert.equal(asked.text, "Send the report")
  await fromApp(page, {type: "unlock-proof", id: asked.id, origin: "https://joseph.example", signature: "c2ln"})
  await tick(page)

  const [message] = await sent(page)
  assert.equal(JSON.parse(message.assist).nonce, "nonce-1")
})

test("words thrown away take their nonce with them", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "Thank you.")
  // Words Whisper may have made up wait for the user.
  assert.equal((await lastState(page)).state, "unsure")
  await fromApp(page, {type: "assist-discard"})
  assert.equal(await page.evaluate(() => hook.proof), null)

  await t.test("and words kept for the user are sent with theirs", async () => {
    await dictate(page, "Thank you.", {proof: "nonce-2"})
    await fromApp(page, {type: "unlocked", was: "locked"})
    await page.click("[data-assist-send]")
    await tick(page)
    const [asked] = await told(page, "unlock-proof")
    assert.equal(asked.nonce, "nonce-2")
  })
})
