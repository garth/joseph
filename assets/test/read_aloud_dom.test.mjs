// Reading replies aloud (assets/js/read_aloud.js) and the assistant
// gesture's send (assets/js/assist.js) in a real browser. The browser's
// speechSynthesis is stood in for by one that records what it is given,
// so that what would be said can be checked, and so is the Android app's
// end of the bridge when a test asks for one. The conversation is a list
// like the dashboard's #messages, which the tests add to as LiveView
// would.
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

const ORIGIN = "http://joseph.test"
const APP_AGENT = "Mozilla/5.0 (Linux; Android 17; Pixel 7) Chrome/140 Mobile Safari/537.36 JosephAndroid/0.4.1"

// The conversation with a message already in it, the box with its
// countdown, and the settings section, as JosephWeb draws them.
const PAGE = `<!doctype html>
<html lang="en"><head></head><body>
<div id="messages" data-filter="all">
  <div id="messages-earlier"><button>Earlier messages</button></div>
  <div id="messages-3"><div class="markdown"><p>An old reply.</p></div></div>
</div>
<form id="message-form">
  <div id="read-aloud" hidden data-messages="messages">
    <p id="read-aloud-notice" data-read-aloud-notice role="status"></p>
    <button type="button" id="read-aloud-stop" data-read-aloud-stop>Stop reading</button>
  </div>
  <textarea id="message-body"></textarea>
  <span id="message-dictation" data-assist="message-assist"></span>
  <div id="message-assist" data-shown="false" inert>
    <p data-assist-words></p>
    <div data-assist-bar></div>
    <button type="button" id="message-assist-cancel" data-assist-cancel>Don't send</button>
    <button type="button" id="message-assist-send" data-assist-send>Send now</button>
  </div>
</form>
<section id="settings-read-aloud">
  <input type="checkbox" id="settings-read-aloud-on" data-read-aloud-on>
  <input type="checkbox" id="settings-read-aloud-device" data-read-aloud-device>
  <button type="button" id="settings-read-aloud-try" data-read-aloud-try>Hear the voice</button>
  <p id="settings-read-aloud-state" data-read-aloud-state></p>
</section>
<script type="module">
  window.said = []
  // Connected to the server, unless the test says not.
  window.liveSocket = {isConnected: () => !window.offline}
  // The app says that the phone is open when it is asked just before a send,
  // unless the test has its screen off (asleep).
  const answer = () => fromApp(window.asleep ? {type: "unlock-failed"} : {type: "unlocked", was: "open"})
  window.submits = 0
  window.calls = []
  // These tests are about the device's own voice, which reads only where
  // the user lets it. server_voice_dom.test.mjs has the server's.
  localStorage.setItem("joseph:read-aloud-device-voice", "on")
  if (location.search.includes("app")) {
    window.JosephAndroid = {
      postMessage(text) {
        const message = JSON.parse(text)
        said.push(message)
        if (message.type === "unlock" && window.hook?.proving && !window.mute) queueMicrotask(answer)
      },
    }
  }
  // A voice that records what it is given and finishes when told to.
  const spoken = []
  let pending = []
  const synth = {
    speak: u => { spoken.push(u.text); pending.push(u) },
    cancel: () => { spoken.push("<cancel>"); const was = pending; pending = []; was.forEach(u => u.onerror && u.onerror({error: "interrupted"})) },
    getVoices: () => [{name: "Test GB", lang: "en-GB", localService: true, default: false}],
    addEventListener: () => {},
    removeEventListener: () => {},
  }
  Object.defineProperty(window, "speechSynthesis", {value: synth, configurable: true})
  window.SpeechSynthesisUtterance = class { constructor(text) { this.text = text } }
  // A Screen Wake Lock that is always granted. The page is not on HTTPS, so
  // the browser gives it none.
  window.locks = []
  Object.defineProperty(Navigator.prototype, "wakeLock", {
    configurable: true,
    get: () => ({
      request: async () => {
        const lock = new EventTarget()
        lock.released = false
        lock.release = async () => { lock.released = true }
        locks.push(lock)
        return lock
      },
    }),
  })
  window.screenHeld = () => locks.filter(lock => !lock.released).length
  window.finishSpeech = () => { const was = pending; pending = []; was.forEach(u => u.onend && u.onend({})) }

  document.getElementById("message-form").addEventListener("submit", e => { e.preventDefault(); submits++ })

  const {ReadAloud, ReadAloudSetting} = await import("/js/read_aloud.js")
  const {assistMounted, assistFinished, assistBusy} = await import("/js/assist.js")
  const {watchAndroid} = await import("/js/android.js")
  watchAndroid()

  const reader = Object.create(ReadAloud)
  reader.el = document.getElementById("read-aloud")
  reader.mounted()
  window.reader = reader
  const setting = Object.create(ReadAloudSetting)
  setting.el = document.getElementById("settings-read-aloud")
  setting.mounted()

  // A stand-in for the Dictation hook of the conversation's box.
  const box = document.getElementById("message-body")
  const hook = {
    el: document.getElementById("message-dictation"),
    state: "idle",
    box: () => box,
    assist: () => calls.push("assist"),
    stop: why => calls.push("stop:" + why),
    say: () => {},
    hint: text => calls.push("hint:" + text),
    write(target, value) { this.ours = true; target.value = value; target.dispatchEvent(new Event("input", {bubbles: true})); this.ours = false },
  }
  window.hook = hook
  window.busy = () => assistBusy()
  window.finished = (text, wasEmpty, limited, faint) => { box.value = text; assistFinished(hook, {text, wasEmpty, limited, faint}) }
  // The box holds value once the dictation has put text in it.
  window.finishedWith = (value, text, wasEmpty) => { box.value = value; assistFinished(hook, {text, wasEmpty}) }
  window.attached = on => document.getElementById("message-form").toggleAttribute("data-has-attachments", on)
  // A page that goes out of sight, as a WebView's does when the phone locks.
  window.visible = (on, {quietly = false} = {}) => {
    Object.defineProperty(document, "visibilityState", {value: on ? "visible" : "hidden", configurable: true})
    if (!quietly) document.dispatchEvent(new Event("visibilitychange"))
  }
  window.dictation = state => window.dispatchEvent(new CustomEvent("joseph:dictation", {detail: {state}}))
  // The message box drawn later than the gesture came.
  window.mountLate = () => assistMounted(hook)
  if (location.search.includes("app") && !location.search.includes("late")) assistMounted(hook)

  // A message as LiveView would add it.
  window.add = (seq, html, {own = false} = {}) => {
    const item = document.createElement("div")
    item.id = "messages-" + seq
    if (own) item.setAttribute("data-own", "true")
    item.innerHTML = own ? "<p>" + html + "</p>" : '<div class="markdown">' + html + "</div>"
    document.getElementById("messages").append(item)
  }
  window.fromApp = message => window.JosephAndroid.onmessage({data: JSON.stringify(message)})
  window.state = () => ({
    spoken: spoken.slice(),
    said: said.slice(),
    calls: calls.slice(),
    stopShown: !document.getElementById("read-aloud").hidden,
    // Whether there is a countdown to stop.
    counting: !document.getElementById("message-assist").inert,
    words: document.getElementById("message-assist").inert ? null : document.querySelector("[data-assist-words]").textContent,
    box: box.value,
    submits,
    stored: localStorage.getItem("joseph:read-aloud"),
    voice: document.getElementById("settings-read-aloud-state").textContent,
    checked: document.getElementById("settings-read-aloud-on").checked,
  })
  window.clear = () => { spoken.length = 0; said.length = 0; calls.length = 0 }
  window.reset = () => { window.clear(); submits = 0; box.value = "" }
  window.ready = true
</script>
</body></html>`

// `beside` is a page in whose browser this one is another tab. Tabs share
// the reading only on HTTPS, which `secure` gives.
async function open(t, {app = false, agent = APP_AGENT, clock = false, path = "/", query = "", secure = false, beside = null} = {}) {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = beside ? beside.context().browser() : await chromium.launch({executablePath: chrome})
  if (!beside) t.after(() => browser.close())
  const page = beside ? await beside.context().newPage() : await (await browser.newContext(app ? {userAgent: agent} : {})).newPage()
  const origin = secure ? ORIGIN.replace("http:", "https:") : ORIGIN
  // The page's own timers, run on by the test.
  if (clock) await page.clock.install()
  page.setDefaultTimeout(5_000)
  const errors = []
  page.on("pageerror", error => errors.push(error.message))
  await page.route(`${origin}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/" || pathname === "/login") return route.fulfill({contentType: "text/html", body: PAGE})
    if (pathname.startsWith("/js/")) {
      const file = join(js, pathname.slice(4))
      if (existsSync(file)) return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  const search = [app ? "app" : "", query].filter(Boolean).join("&")
  await page.goto(`${origin}${path}${search ? `?${search}` : ""}`)
  await page.waitForFunction(() => window.ready).catch(error => {
    throw new Error(`the page did not load: ${errors.join("; ") || error.message}`)
  })
  return page
}

const settle = page => page.evaluate(() => new Promise(resolve => setTimeout(resolve, 20)))

test("reading replies aloud with the browser's voice", {skip}, async t => {
  const page = await open(t)
  const state = () => page.evaluate(() => window.state())
  const clear = () => page.evaluate(() => window.clear())
  const add = (seq, html, opts) => page.evaluate(([s, h, o]) => window.add(s, h, o), [seq, html, opts])

  await t.test("it is off until turned on, and says which voice reads", async () => {
    const now = await state()
    assert.equal(now.checked, false)
    assert.equal(now.stored, null)
    assert.equal(now.voice, "Read by this browser's voice Test GB (en-GB).")
    await add(4, "<p>Not read.</p>")
    await settle(page)
    assert.deepEqual((await state()).spoken, [])
  })

  await t.test("turned on, a new reply is read without its code or addresses", async () => {
    await page.check("#settings-read-aloud-on")
    assert.equal((await state()).stored, "on")
    await clear()
    await add(
      5,
      '<p>Done. See <a href="https://example.com/pr/1">the pull request</a> at https://example.com/pr/1</p><pre><code>mix test</code></pre><ul><li>One</li></ul>'
    )
    await settle(page)
    const now = await state()
    assert.deepEqual(now.spoken, ["<cancel>", "Done. See the pull request at. One."])
    assert.equal(now.stopShown, true)
  })

  await t.test("Stop reading stops it and the button goes", async () => {
    await clear()
    await page.click("#read-aloud-stop")
    const now = await state()
    assert.deepEqual(now.spoken, ["<cancel>"])
    assert.equal(now.stopShown, false)
  })

  await t.test("the user's own messages and messages shown again are not read", async () => {
    await clear()
    await add(6, "Mine", {own: true})
    // A change of view: the list says so and brings a message from before.
    await page.evaluate(() => {
      document.getElementById("messages").dataset.filter = "topic-2"
      window.add(9, "<p>Shown again.</p>")
    })
    await add(2, "<p>Earlier.</p>")
    await settle(page)
    assert.deepEqual((await state()).spoken, [])
  })

  await t.test("replies wait while the microphone is open, and Escape stops reading", async () => {
    await clear()
    await page.evaluate(() => window.dispatchEvent(new CustomEvent("joseph:dictation", {detail: {state: "listening"}})))
    await add(10, "<p>Wait for me.</p>")
    await settle(page)
    assert.deepEqual((await state()).spoken, [])
    await page.evaluate(() => window.dispatchEvent(new CustomEvent("joseph:dictation", {detail: {state: "idle"}})))
    await settle(page)
    assert.deepEqual((await state()).spoken, ["<cancel>", "Wait for me."])
    await page.keyboard.press("Escape")
    assert.equal((await state()).stopShown, false)
  })

  await t.test("replies are read one after another", async () => {
    await clear()
    await add(11, "<p>First.</p>")
    await add(12, "<p>Second.</p>")
    await settle(page)
    assert.deepEqual((await state()).spoken, ["<cancel>", "First."])
    await page.evaluate(() => window.finishSpeech())
    await settle(page)
    assert.deepEqual((await state()).spoken, ["<cancel>", "First.", "<cancel>", "Second."])
    await page.evaluate(() => window.finishSpeech())
    await settle(page)
    assert.equal((await state()).stopShown, false)
  })

  await t.test("a change of view stops what is read and forgets what waits", async () => {
    await clear()
    await add(14, "<p>Being read.</p>")
    await add(15, "<p>Waiting.</p>")
    await settle(page)
    assert.deepEqual((await state()).spoken, ["<cancel>", "Being read."])
    await page.evaluate(() => (document.getElementById("messages").dataset.filter = "topic-5"))
    await settle(page)
    let now = await state()
    assert.equal(now.stopShown, false)
    assert.equal(now.spoken.at(-1), "<cancel>")
    await page.evaluate(() => window.finishSpeech())
    await settle(page)
    now = await state()
    assert.ok(!now.spoken.includes("Waiting."))
  })

  await t.test("turned off, nothing more is read", async () => {
    await page.uncheck("#settings-read-aloud-on")
    await clear()
    await add(13, "<p>Quiet.</p>")
    await settle(page)
    assert.deepEqual((await state()).spoken, [])
    assert.equal((await state()).stored, null)
  })
})

for (const app of [false, true]) {
  test(`the screen is kept on while a reply is read, in ${app ? "the app" : "a browser"}`, {skip}, async t => {
    const page = await open(t, {app})
    const add = (seq, html) => page.evaluate(([s, h]) => window.add(s, h), [seq, html])
    const held = async () => {
      await settle(page)
      return page.evaluate(() => window.screenHeld())
    }
    const finish = async () => {
      if (!app) return page.evaluate(() => window.finishSpeech())
      const {said} = await page.evaluate(() => window.state())
      const {id} = said.findLast(m => m.type === "speak")
      await page.evaluate(id => window.fromApp({type: "speech", id, state: "done"}), id)
    }

    // The setting for the screen is off, and so is reading aloud.
    await add(4, "<p>Not read.</p>")
    assert.equal(await held(), 0)

    await page.check("#settings-read-aloud-on")
    assert.equal(await held(), 0)
    await add(5, "<p>First.</p>")
    await add(6, "<p>Second.</p>")
    assert.equal(await held(), 1)
    await finish()
    assert.equal(await held(), 1, "the second reply is being read")
    await finish()
    assert.equal(await held(), 0)

    await add(7, "<p>Stopped.</p>")
    assert.equal(await held(), 1)
    await page.click("#read-aloud-stop")
    assert.equal(await held(), 0)

    await add(8, "<p>Cut short.</p>")
    assert.equal(await held(), 1)
    await page.evaluate(() => window.dictation("listening"))
    assert.equal(await held(), 0, "the dictation's own hold is the Dictation hook's")
  })
}

test("reading replies aloud in the Android app, and the assistant's send", {skip}, async t => {
  const page = await open(t, {app: true})
  const state = () => page.evaluate(() => window.state())
  const clear = () => page.evaluate(() => window.clear())
  const fromApp = message => page.evaluate(m => window.fromApp(m), message)
  const add = (seq, html) => page.evaluate(([s, h]) => window.add(s, h), [seq, html])

  await t.test("the settings ask the app which voice reads", async () => {
    const now = await state()
    assert.ok(now.said.some(m => m.type === "speech-info"))
    await fromApp({type: "speech-info", engine: "Speech Services by Google", voice: "en-gb-x-gbd-local", ready: true})
    assert.equal((await state()).voice, "Read by Speech Services by Google, voice en-gb-x-gbd-local.")
  })

  await t.test("a reply goes to the app's text-to-speech, and its end hides the button", async () => {
    await page.check("#settings-read-aloud-on")
    await clear()
    await add(20, "<p>Hello from Joseph</p>")
    await settle(page)
    let now = await state()
    const speak = now.said.find(m => m.type === "speak")
    assert.deepEqual(speak.chunks, ["Hello from Joseph."])
    assert.deepEqual(now.spoken, [])
    assert.equal(now.stopShown, true)
    await fromApp({type: "speech", id: speak.id, state: "done"})
    now = await state()
    assert.equal(now.stopShown, false)
  })

  await t.test("Stop reading tells the app to stop", async () => {
    await add(21, "<p>Long reply</p>")
    await settle(page)
    await clear()
    await page.click("#read-aloud-stop")
    // The second is for the gesture's reply, should that still be waited for.
    assert.deepEqual((await state()).said, [{type: "speak-stop"}, {type: "speak-stop", due: true}])
  })

  await t.test("a reading that gives way to the microphone leaves the wait for the gesture's reply alone", async () => {
    await add(22, "<p>Another reply</p>")
    await settle(page)
    await clear()
    await page.evaluate(() => {
      for (const state of ["listening", "idle"]) window.dispatchEvent(new CustomEvent("joseph:dictation", {detail: {state}}))
    })
    assert.deepEqual((await state()).said, [{type: "speak-stop"}])
  })

  await t.test("the gesture starts the box's dictation and says it was taken", async () => {
    await clear()
    await fromApp({type: "assist"})
    const now = await state()
    assert.deepEqual(now.calls, ["assist"])
    assert.ok(now.said.some(m => m.type === "assist-taken"))
  })

  await t.test("with the phone open, the words are sent after a countdown", async () => {
    await clear()
    await page.evaluate(() => window.finished("Book a table", true))
    let now = await state()
    assert.deepEqual(now.said, [{type: "assist-state", state: "sending", text: "Book a table"}, {type: "unlock"}])
    await fromApp({type: "unlocked", was: "open"})
    now = await state()
    assert.equal(now.counting, true)
    await page.waitForFunction(() => window.state().submits === 1, null, {timeout: 4_500})
    now = await state()
    assert.equal(now.counting, false)
    // Read-aloud is on, so the app is told that the reply will be read.
    assert.deepEqual(now.said.at(-1), {type: "assist-state", state: "sent", aloud: true})
  })

  await t.test("Don't send leaves the words in the box", async () => {
    await clear()
    await page.evaluate(() => window.finished("Call Sam", true))
    await fromApp({type: "unlocked", was: "open"})
    await page.click("#message-assist-cancel")
    await page.evaluate(() => new Promise(resolve => setTimeout(resolve, 3_300)))
    const now = await state()
    assert.equal(now.submits, 1)
    assert.equal(now.counting, false)
    assert.equal(now.box, "Call Sam")
    assert.ok(now.said.some(m => m.type === "assist-state" && m.state === "kept"))
  })

  await t.test("typing in the box stops the countdown, and Send now sends at once", async () => {
    await page.evaluate(() => window.finished("Remind me", true))
    await fromApp({type: "unlocked", was: "open"})
    await page.click("#message-body")
    assert.equal((await state()).counting, false)
    await page.evaluate(() => window.finished("Remind me again", true))
    await fromApp({type: "unlocked", was: "open"})
    await page.click("#message-assist-send")
    assert.equal((await state()).submits, 2)
  })

  await t.test("after an unlock over the lock screen the same countdown runs, with the words", async () => {
    await page.evaluate(() => window.finished("Over the lock screen", true))
    await fromApp({type: "unlocked", was: "locked"})
    let now = await state()
    assert.equal(now.submits, 2)
    assert.equal(now.counting, true)
    assert.equal(now.words, "Over the lock screen")
    // Left alone, the words go, once.
    await page.waitForFunction(() => window.state().submits === 3, null, {timeout: 4_500})
    now = await state()
    assert.equal(now.counting, false)
  })

  await t.test("Don't send after an unlock sends nothing", async () => {
    await clear()
    await page.evaluate(() => window.finished("Not after all", true))
    await fromApp({type: "unlocked", was: "locked"})
    await page.click("#message-assist-cancel")
    await page.evaluate(() => new Promise(resolve => setTimeout(resolve, 3_300)))
    const now = await state()
    assert.equal(now.submits, 3)
    assert.equal(now.box, "Not after all")
    assert.ok(now.said.some(m => m.type === "assist-state" && m.state === "kept"))
  })

  await t.test("if the user does not unlock, the words are kept until they do", async () => {
    await clear()
    await page.evaluate(() => window.finished("Kept for later", true))
    await fromApp({type: "unlock-failed"})
    let now = await state()
    assert.ok(now.said.some(m => m.type === "assist-state" && m.state === "kept"))
    assert.ok(now.calls.includes("hint:Unlock the phone to send this"))
    assert.equal(now.submits, 3)
    await fromApp({type: "unlocked", was: "locked"})
    assert.equal((await state()).counting, true)
    await page.click("#message-assist-send")
    assert.equal((await state()).submits, 4)
  })

  await t.test("the app's screen can throw the kept words away", async () => {
    await page.evaluate(() => window.finished("Throw me away", true))
    await fromApp({type: "unlock-failed"})
    await fromApp({type: "assist-discard"})
    const now = await state()
    assert.equal(now.box, "")
    assert.equal(now.submits, 4)
  })

  await t.test("words added to a draft are never sent by themselves", async () => {
    await clear()
    await page.evaluate(() => window.finished("A draft and more", false))
    const now = await state()
    assert.deepEqual(now.said, [{type: "assist-state", state: "draft"}])
    assert.equal(now.submits, 4)
  })

  await t.test("with read-aloud off, the app is told that the reply will not be read", async () => {
    await clear()
    await page.uncheck("#settings-read-aloud-on")
    // Nothing is being read, but the reply to the words just sent may be waited for.
    assert.deepEqual((await state()).said, [{type: "speak-stop", due: true}])
    await clear()
    await page.evaluate(() => window.finished("Book a table", true))
    await fromApp({type: "unlocked", was: "open"})
    await page.click("#message-assist-send")
    const now = await state()
    assert.equal(now.submits, 5)
    assert.deepEqual(now.said.at(-1), {type: "assist-state", state: "sent", aloud: false})
  })
})

test("a gesture's dictation and its send hold off the reload after an update", {skip}, async t => {
  const page = await open(t, {app: true, clock: true})
  const busy = () => page.evaluate(() => window.busy())
  const fromApp = message => page.evaluate(m => window.fromApp(m), message)

  assert.equal(await busy(), false)
  await page.evaluate(() => (window.hook.assisting = {wasEmpty: true}))
  assert.equal(await busy(), true)
  await page.evaluate(() => {
    window.hook.assisting = null
    window.finished("Book a table", true)
  })
  assert.equal(await busy(), true, "waiting for the unlock")
  await fromApp({type: "unlocked", was: "open"})
  assert.equal(await busy(), true, "counting down")
  await page.clock.runFor(4_000)
  assert.equal(await busy(), false, "sent")

  // Words kept in the box come back after a reload, so they do not hold it.
  await page.evaluate(() => window.finished("Not unlocked", true))
  await fromApp({type: "unlock-failed"})
  assert.equal(await busy(), false)
})

test("the settings offer the assistant from app 0.4.1 on", {skip}, async t => {
  // 0.4.0 is the app with the camera for the login page, and no more.
  for (const [version, hidden] of [["0.4.0", true], ["0.4.1", false]]) {
    const page = await open(t, {app: true, agent: APP_AGENT.replace(/[^/]+$/, version)})
    const isHidden = await page.evaluate(async () => {
      const {AssistantSetting} = await import("/js/assist.js")
      const el = document.createElement("section")
      el.hidden = true
      el.innerHTML = "<p data-assistant-state></p><button data-assistant-open></button>"
      const setting = Object.create(AssistantSetting)
      setting.el = el
      setting.mounted()
      return el.hidden
    })
    assert.equal(isHidden, hidden, version)
  }
})

test("the assistant's send is held back when it should be", {skip}, async t => {
  const page = await open(t, {app: true, clock: true})
  const state = () => page.evaluate(() => window.state())
  const clear = () => page.evaluate(() => window.reset())
  const fromApp = message => page.evaluate(m => window.fromApp(m), message)
  const run = ms => page.clock.runFor(ms)
  const kept = said => said.some(m => m.type === "assist-state" && m.state === "kept")
  const countdown = async text => {
    await page.evaluate(t => window.finished(t, true), text)
    await fromApp({type: "unlocked", was: "open"})
    assert.equal((await state()).counting, true)
  }

  await t.test("a dictation started during the countdown stops it", async () => {
    await clear()
    await countdown("Push to talk")
    await page.evaluate(() => window.dictation("starting"))
    let now = await state()
    assert.equal(now.counting, false)
    assert.ok(kept(now.said))
    await run(4_000)
    now = await state()
    assert.equal(now.submits, 0)
    assert.equal(now.box, "Push to talk")
  })

  await t.test("the page going out of sight stops it", async () => {
    await clear()
    await countdown("Locked meanwhile")
    await page.evaluate(() => window.visible(false))
    assert.equal((await state()).counting, false)
    await run(4_000)
    const now = await state()
    assert.equal(now.submits, 0)
    assert.ok(kept(now.said))
    await page.evaluate(() => window.visible(true))
  })

  await t.test("at nought nothing is sent from a hidden page or during a dictation", async () => {
    await clear()
    await countdown("Hidden at the end")
    await page.evaluate(() => window.visible(false, {quietly: true}))
    await run(4_000)
    let now = await state()
    assert.equal(now.submits, 0)
    assert.equal(now.counting, false)
    assert.ok(kept(now.said))
    await page.evaluate(() => window.visible(true, {quietly: true}))

    await countdown("Talking at the end")
    await page.evaluate(() => (window.hook.state = "listening"))
    await run(4_000)
    now = await state()
    assert.equal(now.submits, 0)
    await page.evaluate(() => (window.hook.state = "idle"))
  })

  await t.test("files attached during the countdown keep the words back", async () => {
    await clear()
    await countdown("With a file")
    await page.evaluate(() => window.attached(true))
    await run(4_000)
    const now = await state()
    assert.equal(now.submits, 0)
    assert.ok(kept(now.said))
    await page.evaluate(() => window.attached(false))
  })

  await t.test("words are a draft when the box held more by the end, or files wait", async () => {
    await clear()
    await page.evaluate(() => window.finishedWith("Shared meanwhile Book a table", "Book a table", true))
    assert.deepEqual((await state()).said, [{type: "assist-state", state: "draft"}])
    await clear()
    await page.evaluate(() => window.attached(true))
    await page.evaluate(() => window.finished("Send the photo", true))
    assert.deepEqual((await state()).said, [{type: "assist-state", state: "draft"}])
    await page.evaluate(() => window.attached(false))
    await fromApp({type: "unlocked", was: "locked"})
    await run(4_000)
    assert.equal((await state()).submits, 0)
  })

  await t.test("words of a dictation that ran to its longest are kept", async () => {
    await clear()
    await page.evaluate(() => window.finished("Talk nearby", true, true))
    let now = await state()
    assert.deepEqual(now.said, [{type: "assist-state", state: "long"}])
    assert.deepEqual(now.calls, ["hint:Stopped after 30 seconds, and not sent"])
    await fromApp({type: "unlocked", was: "locked"})
    await run(4_000)
    now = await state()
    assert.equal(now.submits, 0)
    assert.equal(now.box, "Talk nearby")
  })

  await t.test("words that may not be the user's are shown, and sent only on an unlock for them", async () => {
    for (const [text, faint] of [["Thank you.", false], ["Book a table", true]]) {
      await clear()
      await page.evaluate(([t, f]) => window.finished(t, true, false, f), [text, faint])
      let now = await state()
      assert.deepEqual(now.said, [{type: "assist-state", state: "unsure", text}])
      assert.deepEqual(now.calls, ["hint:Not sent: check that these are your words"])
      assert.equal(now.counting, false)
      await run(4_000)
      assert.equal((await state()).submits, 0)
    }
    // The cover's "Unlock and send".
    await fromApp({type: "unlocked", was: "locked"})
    await run(4_000)
    assert.equal((await state()).submits, 1)

    await page.evaluate(() => window.finished("I have a question.", true))
    await fromApp({type: "assist-discard"})
    const now = await state()
    assert.equal(now.box, "")
    assert.equal(now.submits, 1)
  })

  await t.test("a correction during the countdown shows in its words", async () => {
    await clear()
    await countdown("Call Zara")
    await page.evaluate(() => window.hook.write(document.getElementById("message-body"), "Call Sara"))
    const now = await state()
    assert.equal(now.counting, true)
    assert.equal(now.words, "Call Sara")
    await page.click("#message-assist-cancel")
  })

  await t.test("the screen going off while the unlock is asked for gives the words up", async () => {
    await clear()
    await page.evaluate(() => window.finished("Put away unsent", true))
    await fromApp({type: "screen-off"})
    // Android says so of the prompt too, a moment later.
    await fromApp({type: "unlock-failed"})
    // The phone is woken and unlocked for something else.
    await fromApp({type: "unlocked", was: "locked"})
    await run(4_000)
    const now = await state()
    assert.ok(!kept(now.said), "the app would offer to unlock and send")
    assert.equal(now.said.at(-1).state, "idle")
    assert.equal(now.counting, false)
    assert.equal(now.submits, 0)
    assert.equal(now.box, "Put away unsent")
  })

  await t.test("the screen going off stops it", async () => {
    await clear()
    await countdown("Screen off")
    await fromApp({type: "screen-off"})
    await fromApp({type: "unlocked", was: "locked"})
    await run(4_000)
    const now = await state()
    assert.equal(now.counting, false)
    assert.equal(now.submits, 0)
    assert.equal(now.box, "Screen off")
    assert.equal(now.said.at(-1).state, "idle")
  })

  await t.test("the screen going off after backing out of the unlock leaves nothing to send", async () => {
    await clear()
    await page.evaluate(() => window.finished("Tell Joseph to", true))
    await fromApp({type: "unlock-failed"})
    assert.equal((await state()).said.at(-1).state, "kept")
    await fromApp({type: "screen-off"})
    await fromApp({type: "unlocked", was: "locked"})
    await run(4_000)
    const now = await state()
    assert.equal(now.said.at(-1).state, "idle")
    assert.equal(now.submits, 0)
    assert.equal(now.box, "Tell Joseph to")
  })

  await t.test("a new gesture forgets an unlock that was waited for", async () => {
    await clear()
    await page.evaluate(() => window.finished("Never unlocked", true))
    await fromApp({type: "unlock-failed"})
    await fromApp({type: "assist"})
    // The new dictation's words go into the box beside the kept ones: a draft.
    await page.evaluate(() => window.finishedWith("Never unlocked and more", "and more", false))
    // The draft's cover offers to unlock, to see it.
    await fromApp({type: "unlocked", was: "locked"})
    await run(4_000)
    assert.equal((await state()).submits, 0)
  })
})

test("a gesture the page cannot take at once", {skip}, async t => {
  await t.test("is dropped once it is older than the app waits", async t => {
    const page = await open(t, {app: true, clock: true, query: "late"})
    await page.evaluate(() => window.fromApp({type: "assist"}))
    await page.clock.runFor(16_000)
    await page.evaluate(() => window.mountLate())
    assert.deepEqual((await page.evaluate(() => window.state())).calls, [])
  })

  await t.test("starts when the box is drawn soon after", async t => {
    const page = await open(t, {app: true, clock: true, query: "late"})
    await page.evaluate(() => window.fromApp({type: "assist"}))
    await page.clock.runFor(5_000)
    await page.evaluate(() => window.mountLate())
    assert.deepEqual((await page.evaluate(() => window.state())).calls, ["assist"])
  })

  await t.test("is dropped when the screen goes off before the box is drawn", async t => {
    const page = await open(t, {app: true, clock: true, query: "late"})
    await page.evaluate(() => window.fromApp({type: "assist", locked: true}))
    await page.evaluate(() => window.fromApp({type: "screen-off"}))
    await page.evaluate(() => window.mountLate())
    assert.deepEqual((await page.evaluate(() => window.state())).calls, [])
    // The next gesture counts as ever.
    await page.evaluate(() => window.fromApp({type: "assist"}))
    assert.deepEqual((await page.evaluate(() => window.state())).calls, ["assist"])
  })

  await t.test("on the login page, tells the app's cover so", async t => {
    const page = await open(t, {app: true, path: "/login", query: "late"})
    await page.evaluate(() => window.fromApp({type: "assist"}))
    const said = (await page.evaluate(() => window.state())).said
    assert.ok(said.some(m => m.type === "assist-state" && m.state === "login"))
  })
})

test("of two tabs one reads each reply", {skip}, async t => {
  const first = await open(t, {secure: true})
  const second = await open(t, {secure: true, beside: first})
  assert.equal(await first.evaluate(() => Boolean(navigator.locks)), true)
  const tabs = [first, second]
  const spoken = () => Promise.all(tabs.map(tab => tab.evaluate(() => window.state().spoken.filter(text => text !== "<cancel>"))))
  const add = (seq, html) => Promise.all(tabs.map(tab => tab.evaluate(([s, h]) => window.add(s, h), [seq, html])))
  const clear = () => Promise.all(tabs.map(tab => tab.evaluate(() => (window.finishSpeech(), window.clear()))))
  const visible = (tab, on) => tab.evaluate(on => window.visible(on), on)
  // Longer than a tab out of sight leaves a reply to the others.
  const decided = () => first.waitForTimeout(1_300)
  await first.check("#settings-read-aloud-on")

  await t.test("both in sight", async () => {
    await add(4, "<p>Once only.</p>")
    await decided()
    assert.deepEqual((await spoken()).flat(), ["Once only."])
    await clear()
  })

  await t.test("the one in sight reads, and goes on when it is out of sight", async () => {
    await visible(first, false)
    await add(5, "<p>In the second tab.</p>")
    await decided()
    assert.deepEqual(await spoken(), [[], ["In the second tab."]])
    await visible(first, true)
    await visible(second, false)
    await add(6, "<p>After that one.</p>")
    await decided()
    assert.deepEqual(await spoken(), [[], ["In the second tab."]])
    await second.evaluate(() => window.finishSpeech())
    await settle(second)
    assert.deepEqual(await spoken(), [[], ["In the second tab.", "After that one."]])
    await clear()
  })

  await t.test("a tab out of sight reads what no other shows", async () => {
    await second.evaluate(() => window.add(7, "<p>Nobody else has it.</p>"))
    await decided()
    assert.deepEqual(await spoken(), [[], ["Nobody else has it."]])
    await clear()
  })

  await t.test("a change of view meanwhile drops the reply", async () => {
    await visible(second, true)
    await first.evaluate(() => window.add(8, "<p>Of the view before.</p>"))
    await settle(first)
    await first.evaluate(() => (document.getElementById("messages").dataset.filter = "topic-2"))
    await decided()
    assert.deepEqual(await spoken(), [[], []])
  })

  await t.test("the same number in another conversation is another reply", async () => {
    await add(9, "<p>Of the first conversation.</p>")
    await decided()
    await clear()
    await Promise.all(tabs.map(tab => tab.evaluate(() => {
      const reader = document.getElementById("messages")
      reader.replaceChildren()
      window.reader.highest = 0
      window.add(9, "<p>Of the second.</p>")
    })))
    await decided()
    assert.deepEqual((await spoken()).flat(), ["Of the second."])
  })
})
