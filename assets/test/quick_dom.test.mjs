// A quick answer over the lock screen (assets/js/assist.js and the
// Dictation hook, Joseph.QuickAnswers on the server), in a real browser
// that says it is the Android app. The dictation channel and the app are
// stand-ins: the test says what the server and the app send, and reads
// what the page pushed to the one and told the other. The level of each
// frame from Chromium's fake microphone is replaced with the test's: a
// quiet room and then clear speech, so that the words count as the user's.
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
  // A Screen Wake Lock that is always granted, and counted.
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
  window.said = []
  window.submits = 0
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
  document.getElementById("message-form").addEventListener("submit", e => { e.preventDefault(); submits++ })
  const {watchAndroid} = await import("/js/android.js")
  watchAndroid()
  const {Dictation} = await import("/js/dictation.js")
  const {assistBusy} = await import("/js/assist.js")
  window.busy = () => assistBusy()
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
  window.counting = () => document.getElementById("message-assist").dataset.shown === "true"
  window.box = () => document.getElementById("message-body").value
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

// The gesture comes, the dictation's channel joins with what the server
// offers, the app's screen is tapped to stop it, and the server sends the
// words it wrote down.
async function dictate(page, text, {locked = true, quick = true, correcting = false, screenOff = false} = {}) {
  await page.evaluate(() => (said.length = 0))
  const before = await page.evaluate(() => channels.length)
  await page.evaluate(locked => fromApp(locked === null ? {type: "assist"} : {type: "assist", locked}), locked)
  await page.waitForFunction(n => channels.length === n + 1 && hook.state === "listening", before)
  await page.evaluate(quick => channels.at(-1).joinOk({max_seconds: 120, turn: false, quick}), quick)
  // The room is heard first, then speech, which is still going at the tap.
  await page.waitForTimeout(400)
  await page.evaluate(() => (window.level = 0.5))
  await page.waitForTimeout(700)
  await page.evaluate(off => fromApp({type: off ? "screen-off" : "assist-stop"}), screenOff)
  await page.evaluate(() => (window.level = 0.01))
  await page.waitForFunction(() => hook.state === "transcribing")
  await page.evaluate(([text, correcting]) => channels.at(-1).says("final", {text, correcting}), [text, correcting])
}

const states = page => page.evaluate(() => states())
const fromApp = (page, message) => page.evaluate(m => fromApp(m), message)
const answers = (page, status, payload) => page.evaluate(([s, p]) => channels.at(-1).answers("quick", s, p), [status, payload])
// The unlock starts the countdown, and nothing goes before it is over.
async function unlockAndSend(page) {
  const before = await page.evaluate(() => submits)
  await fromApp(page, {type: "unlocked", was: "locked"})
  await tick(page)
  assert.equal(await page.evaluate(() => submits), before, "sent before the countdown was over")
  assert.equal(await page.evaluate(() => counting()), true)
  await page.click("[data-assist-send]")
}
const tick = page => page.evaluate(() => new Promise(resolve => setTimeout(resolve, 20)))

test("over the lock screen the server is asked, and its answer goes to the app's screen", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's twelve times twelve?")

  // No words go with the question: the server answers what it heard.
  const [asked] = await page.evaluate(() => pushed("quick"))
  assert.deepEqual(asked.payload, {})
  assert.equal(asked.timeout, 10_000)
  assert.deepEqual(await states(page), [{type: "assist-state", state: "asking", text: "What's twelve times twelve?"}])
  assert.deepEqual(await page.evaluate(() => told("unlock")), [])
  assert.equal(await page.evaluate(() => channels.at(-1).left), false)

  await answers(page, "ok", {lane: "quick", kind: "sum", answer: "144."})
  await tick(page)
  assert.deepEqual((await states(page)).at(-1), {type: "assist-state", state: "answer", text: "144.", speak: false})
  assert.deepEqual(await page.evaluate(() => told("unlock")), [])
  assert.equal(await page.evaluate(() => channels.at(-1).left), true)
  assert.equal(await page.evaluate(() => submits), 0)

  await t.test("Done throws the words away, and nothing is sent", async () => {
    await fromApp(page, {type: "assist-discard"})
    assert.equal(await page.evaluate(() => box()), "")
    assert.equal((await states(page)).at(-1).state, "idle")
    // An unlock afterwards has nothing to send.
    await fromApp(page, {type: "unlocked", was: "locked"})
    assert.equal(await page.evaluate(() => submits), 0)
  })
})

test("the answer is read in the phone's voice when reading aloud is on and that voice may read", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => {
    localStorage.setItem("joseph:read-aloud", "on")
    localStorage.setItem("joseph:read-aloud-device-voice", "on")
  })
  await dictate(page, "How far is the moon?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "About 384,400 kilometres."})
  await tick(page)
  assert.deepEqual((await states(page)).at(-1), {
    type: "assist-state",
    state: "answer",
    text: "About 384,400 kilometres.",
    speak: true,
  })
})

// The phone's own voice reads one thing at a time: a new "speak" takes the
// place of the last, so a reply has to wait for the answer to be over.
async function phoneAnswers(t) {
  const page = await open(t)
  await page.evaluate(async () => {
    localStorage.setItem("joseph:read-aloud", "on")
    localStorage.setItem("joseph:read-aloud-device-voice", "on")
    window.speaker = (await import("/js/read_aloud.js")).speaker
  })
  await dictate(page, "How far is the moon?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "About 384,400 kilometres."})
  await tick(page)
  await page.evaluate(() => speaker.add(["A reply from Joseph."]))
  await tick(page)
  assert.deepEqual(await page.evaluate(() => told("speak")), [], "the reply cut the answer off")
  return page
}

const spoken = page => page.evaluate(() => told("speak").map(m => m.chunks))

test("a reply that comes while the phone's voice reads the answer waits for it", {skip}, async t => {
  for (const state of ["done", "error", "stopped"]) {
    await t.test(`until the app says ${state}`, async t => {
      const page = await phoneAnswers(t)
      await fromApp(page, {type: "speech", id: "quick-answer", state: "start"})
      await tick(page)
      assert.deepEqual(await spoken(page), [])
      await fromApp(page, {type: "speech", id: "quick-answer", state})
      await page.waitForFunction(() => told("speak").length === 1)
      assert.deepEqual(await spoken(page), [["A reply from Joseph."]])
      assert.deepEqual(await page.evaluate(() => told("speak-stop")), [])
    })
  }

  await t.test("until the user is done with it", async t => {
    const page = await phoneAnswers(t)
    await fromApp(page, {type: "assist-discard"})
    await page.waitForFunction(() => told("speak").length === 1)
    // The answer is stopped before the reply is read, never after.
    const order = await page.evaluate(() => said.map(m => m.type).filter(type => type.startsWith("speak")))
    assert.deepEqual(order, ["speak-stop", "speak"])
  })
})

test("a reply that comes while the server decides waits for the answer in the phone's voice too", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(async () => {
    localStorage.setItem("joseph:read-aloud", "on")
    localStorage.setItem("joseph:read-aloud-device-voice", "on")
    window.speaker = (await import("/js/read_aloud.js")).speaker
  })
  await dictate(page, "How far is the moon?")
  await page.evaluate(() => speaker.add(["A reply from Joseph."]))
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "About 384,400 kilometres."})
  await tick(page)
  const order = await page.evaluate(() =>
    said.map(m => m.state ?? m.type).filter(what => what === "answer" || what.startsWith("speak")),
  )
  assert.deepEqual(order, ["answer"])
  await fromApp(page, {type: "speech", id: "quick-answer", state: "done"})
  await page.waitForFunction(() => told("speak").length === 1)
})

// A reply read while the server decides would be cut off by the answer.
async function replyMeanwhile(t, after) {
  const page = await open(t, {version: "0.6.0"})
  await withVoice(page)
  await page.evaluate(async () => {
    const {ReadAloud, speaker} = await import("/js/read_aloud.js")
    const el = document.createElement("div")
    el.innerHTML = "<p data-read-aloud-notice></p><button data-read-aloud-stop></button>"
    document.body.append(el)
    const reader = Object.create(ReadAloud)
    reader.el = el
    reader.mounted()
    window.speaker = speaker
    // It comes while the words are being written down.
    window.addEventListener("joseph:dictation", e => e.detail.state === "transcribing" && speaker.add(["A reply from Joseph."]))
  })
  await dictate(page, "What's the capital of France?", after)
  await tick(page)
  return page
}

test("a reply that comes before the answer is read after it, whole", {skip}, async t => {
  const page = await replyMeanwhile(t)
  assert.deepEqual(await page.evaluate(() => told("play-start")), [])
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await page.waitForFunction(() => told("play-end").length === 1)
  await tick(page)
  assert.deepEqual(await page.evaluate(() => told("play-start").map(m => m.id)), ["quick-answer"])
  await fromApp(page, {type: "speech", id: "quick-answer", state: "done"})
  await page.waitForFunction(() => told("play-start").length === 2)
  assert.deepEqual(await page.evaluate(() => told("speak-stop")), [])
})

test("a reply that waited for an answer is read when none comes", {skip}, async t => {
  const endings = {
    "the server leaves the words to Joseph": page => answers(page, "ok", {lane: "unlock"}),
    "the server does not answer": page => answers(page, "timeout"),
    "the user is done": page => fromApp(page, {type: "assist-discard"}),
    "the user unlocks": page => fromApp(page, {type: "unlocked", was: "locked"}),
    "the screen goes off": page => fromApp(page, {type: "screen-off"}),
    "the answer is empty": page => answers(page, "ok", {lane: "quick", kind: "sum", answer: ""}),
  }
  for (const [what, end] of Object.entries(endings)) {
    await t.test(`since ${what}`, async t => {
      const page = await replyMeanwhile(t)
      assert.deepEqual(await page.evaluate(() => told("play-start")), [])
      await end(page)
      await page.waitForFunction(() => told("play-start").length === 1)
      assert.notEqual(await page.evaluate(() => told("play-start")[0].id), "quick-answer")
    })
  }
  await t.test("since no quick answers are on offer", async t => {
    const page = await replyMeanwhile(t, {quick: false})
    await page.waitForFunction(() => told("play-start").length === 1)
  })
})

// The server has a voice, and answers each piece of text with these bytes.
async function withVoice(page, {refuse = false} = {}) {
  const asked = []
  await page.route("**/speech", route => {
    asked.push(route.request().postDataJSON().text)
    if (refuse) return route.fulfill({status: 503, contentType: "application/json", body: '{"error":"off"}'})
    return route.fulfill({contentType: "audio/wav", body: "RIFF"})
  })
  await page.evaluate(() => {
    localStorage.setItem("joseph:read-aloud", "on")
    const meta = document.createElement("meta")
    meta.name = "joseph-speech"
    document.head.append(meta)
  })
  return asked
}

const ANSWERED = {type: "assist-state", state: "answer", text: "Paris."}

test("the answer is played in the server's voice, by an app that can", {skip}, async t => {
  const page = await open(t, {version: "0.6.0"})
  const asked = await withVoice(page)
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  assert.deepEqual((await states(page)).at(-1), {...ANSWERED, speak: false, play: true})
  await page.waitForFunction(() => told("play-end").length === 1)
  assert.deepEqual(asked, ["Paris."])
  // The app hears of the answer before it is asked to play anything.
  const order = await page.evaluate(() => said.map(m => m.state ?? m.type).filter(what => what === "answer" || what.startsWith("play")))
  assert.deepEqual(order, ["answer", "play-start", "play", "play-end"])
  assert.deepEqual(await page.evaluate(() => told("play-start")), [{type: "play-start", id: "quick-answer"}])
  assert.deepEqual(await page.evaluate(() => told("speak")), [])
})

for (const message of [{type: "assist-discard"}, {type: "unlocked", was: "locked"}, {type: "assist", locked: true}]) {
  test(`the answer being played stops for ${message.type}`, {skip}, async t => {
    const page = await open(t, {version: "0.6.0"})
    await withVoice(page)
    await dictate(page, "What's the capital of France?")
    await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
    await page.waitForFunction(() => told("play-end").length === 1)
    assert.deepEqual(await page.evaluate(() => told("speak-stop")), [])
    await fromApp(page, message)
    assert.equal((await page.evaluate(() => told("speak-stop"))).length, 1)
  })
}

test("when the server cannot make the answer's speech the app is told, and the phone's voice is not used", {skip}, async t => {
  const page = await open(t, {version: "0.6.0"})
  await withVoice(page, {refuse: true})
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await page.waitForFunction(() => told("play-end").length === 1)
  assert.deepEqual(await page.evaluate(() => told("play-end")), [{type: "play-end", id: "quick-answer", failed: true}])
  assert.deepEqual(await page.evaluate(() => told("speak")), [])
})

// A reply that comes to the conversation while the answer is being made.
test("a reply that comes while the answer is played does not cut it off, and is read after it", {skip}, async t => {
  const page = await open(t, {version: "0.6.0"})
  await withVoice(page)
  // The answer's second piece takes a while.
  let release
  const held = new Promise(resolve => (release = resolve))
  await page.route("**/speech", async route => {
    if (route.request().postDataJSON().text.startsWith("It has")) await held
    return route.fulfill({contentType: "audio/wav", body: "RIFF"})
  })
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "The capital of France is Paris. It has two million people."})
  await page.waitForFunction(() => told("play").length === 1)
  await page.evaluate(async () => {
    const {speaker} = await import("/js/read_aloud.js")
    window.speaker = speaker
    speaker.add(["A reply from Joseph."])
  })
  await tick(page)
  assert.deepEqual(await page.evaluate(() => told("play-start").map(m => m.id)), ["quick-answer"])
  release()
  await page.waitForFunction(() => told("play-end").length === 1)
  assert.deepEqual(
    await page.evaluate(() => told("play").map(m => [m.id, m.index])),
    [["quick-answer", 0], ["quick-answer", 1]],
  )
  await fromApp(page, {type: "speech", id: "quick-answer", state: "done"})
  await page.waitForFunction(() => told("play-start").length === 2)
  assert.equal(await page.evaluate(() => told("speak-stop").length), 0)

  // The other way round: the answer takes the place of a reply, and the
  // app's word that the reply has stopped does not end the answer.
  await page.waitForFunction(() => told("play-end").length === 2)
  const reply = await page.evaluate(() => told("play-start").at(-1).id)
  await page.evaluate(async () => (await import("/js/read_aloud.js")).readAnswer("quick-answer", "Yes. It is so.", () => {}))
  await fromApp(page, {type: "speech", id: reply, state: "stopped"})
  await page.waitForFunction(() => told("play-end").length === 3)
  assert.equal(await page.evaluate(() => speaker.speaking()), false)
})

test("a reply that waited for the answer is not read into the next gesture's microphone", {skip}, async t => {
  const page = await open(t, {version: "0.6.0"})
  await withVoice(page)
  // The hook by the message box hears of the microphone.
  await page.evaluate(async () => {
    const {ReadAloud} = await import("/js/read_aloud.js")
    const el = document.createElement("div")
    el.innerHTML = "<p data-read-aloud-notice></p><button data-read-aloud-stop></button>"
    document.body.append(el)
    const reader = Object.create(ReadAloud)
    reader.el = el
    reader.mounted()
  })
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await page.waitForFunction(() => told("play-end").length === 1)
  await page.evaluate(async () => (await import("/js/read_aloud.js")).speaker.add(["A reply from Joseph."]))
  await fromApp(page, {type: "assist", locked: true})
  await page.waitForFunction(() => hook.state === "listening")
  await tick(page)
  assert.deepEqual(await page.evaluate(() => told("play-start").map(m => m.id)), ["quick-answer"])
  assert.equal(await page.evaluate(async () => (await import("/js/read_aloud.js")).speaker.queue.length), 1, "it still waits")
})

test("with no voice on the server the app is told why the answer is not read", {skip}, async t => {
  const page = await open(t, {version: "0.6.0"})
  await page.evaluate(() => localStorage.setItem("joseph:read-aloud", "on"))
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  assert.deepEqual((await states(page)).at(-1), {...ANSWERED, speak: false, silent: "off"})
})

test("an app that cannot play the server's voice shows the answer and stays silent", {skip}, async t => {
  const page = await open(t, {version: "0.5.0"})
  const asked = await withVoice(page)
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  // An app this old does not know the reason, and shows none.
  assert.deepEqual((await states(page)).at(-1), {...ANSWERED, speak: false, silent: "update"})
  assert.deepEqual(await page.evaluate(() => told("play-start")), [])
  assert.deepEqual(asked, [])
})

test("Ask Joseph unlocks and sends the question to Joseph", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  await unlockAndSend(page)
  assert.equal(await page.evaluate(() => submits), 1)
  assert.equal((await states(page)).at(-1).state, "sent")
})

test("what the server will not answer goes on to the unlock, as before", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "Did Zebedee reply to my email?")
  await answers(page, "ok", {lane: "unlock"})
  await tick(page)
  assert.deepEqual((await states(page)).at(-1), {
    type: "assist-state",
    state: "sending",
    text: "Did Zebedee reply to my email?",
  })
  assert.equal((await page.evaluate(() => told("unlock"))).length, 1)
  await unlockAndSend(page)
  assert.equal(await page.evaluate(() => submits), 1)
})

test("an answer that does not come, a refusal and an empty answer all go on to the unlock", {skip}, async t => {
  const page = await open(t)
  for (const [status, payload] of [
    ["timeout", undefined],
    ["error", {reason: "unknown"}],
    ["ok", {lane: "quick", answer: "  "}],
    ["ok", {lane: "quick"}],
    ["ok", {answer: "Paris."}],
  ]) {
    await dictate(page, "What's the capital of France?")
    await answers(page, status, payload)
    await tick(page)
    assert.equal((await states(page)).at(-1).state, "sending", `${status} ${JSON.stringify(payload)}`)
    assert.equal((await page.evaluate(() => told("unlock"))).length, 1)
    await fromApp(page, {type: "assist-discard"})
  }
})

test("unlocking while the server decides sends the words, and a late answer is dropped", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?")
  await unlockAndSend(page)
  assert.equal(await page.evaluate(() => submits), 1)
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  assert.equal((await states(page)).at(-1).state, "sent")
  assert.equal((await states(page)).some(m => m.state === "answer"), false)
})

test("words thrown away while the server decides stay thrown away", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?")
  await fromApp(page, {type: "assist-discard"})
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  assert.equal((await states(page)).at(-1).state, "idle")
  assert.equal(await page.evaluate(() => box()), "")
})

test("the screen going off after an answer clears the question from the box", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  assert.equal(await page.evaluate(() => box()), "What's the capital of France?")
  await fromApp(page, {type: "screen-off"})
  assert.equal(await page.evaluate(() => box()), "")
  assert.equal(await page.evaluate(() => submits), 0)
})

test("the screen going off while the server decides gives the words up, and a late answer is dropped", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?")
  await fromApp(page, {type: "screen-off"})
  assert.equal((await states(page)).at(-1).state, "idle")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  assert.equal((await states(page)).at(-1).state, "idle")
  assert.equal(await page.evaluate(() => box()), "What's the capital of France?")
  assert.equal(await page.evaluate(() => submits), 0)
  // An unlock that comes later is not for them.
  await fromApp(page, {type: "unlocked", was: "locked"})
  assert.equal(await page.evaluate(() => counting()), false)
  assert.equal(await page.evaluate(() => submits), 0)
})

test("the screen going off while the user speaks asks nothing of the server and sends nothing", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?", {screenOff: true})
  await tick(page)
  assert.deepEqual(await page.evaluate(() => pushed("quick")), [])
  assert.equal((await states(page)).at(-1).state, "idle")
  assert.deepEqual(await page.evaluate(() => told("unlock")), [])
  assert.equal(await page.evaluate(() => submits), 0)
})

// "Unlock and send" can be pressed while the server still decides.
test("backing out of the unlock while the server decides asks for no second one", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "Did Zebedee reply to my email?")
  await fromApp(page, {type: "unlock-failed"})
  await answers(page, "ok", {lane: "unlock"})
  await tick(page)
  assert.deepEqual(await page.evaluate(() => told("unlock")), [])
  assert.equal((await states(page)).at(-1).state, "kept")
  assert.equal(await page.evaluate(() => box()), "Did Zebedee reply to my email?")
  assert.equal(await page.evaluate(() => submits), 0)
})

test("backing out while the server decides leaves an answer that comes", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?")
  await fromApp(page, {type: "unlock-failed"})
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  assert.equal((await states(page)).at(-1).state, "answer")
  assert.equal(await page.evaluate(() => submits), 0)
})

test("an answer that comes to a phone locked again is not a reason to send", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  await fromApp(page, {type: "unlock-failed", answer: true})
  assert.equal((await states(page)).at(-1).state, "kept")
  assert.equal(await page.evaluate(() => submits), 0)
  // The question was not answered as far as the user saw, so it stays.
  await fromApp(page, {type: "screen-off"})
  assert.equal(await page.evaluate(() => box()), "What's the capital of France?")
})

test("a PIN cancelled after Ask Joseph leaves the answer, and its question joins no later one", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  const before = await states(page)
  await fromApp(page, {type: "unlock-failed"})
  // The app keeps the answer on its screen, so it is told nothing new.
  assert.deepEqual(await states(page), before)
  assert.equal(await page.evaluate(() => submits), 0)
  await dictate(page, "And of Spain?")
  assert.equal(await page.evaluate(() => box()), "And of Spain?")
  assert.equal(await page.evaluate(() => submits), 0)
})

test("Ask Joseph still sends the question after a PIN cancelled once", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  await fromApp(page, {type: "unlock-failed"})
  await unlockAndSend(page)
  assert.equal(await page.evaluate(() => submits), 1)
  assert.equal(await page.evaluate(() => box()), "What's the capital of France?")
})

test("a new gesture after an answer starts afresh, with the old question gone from the box", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?")
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  await dictate(page, "And of Spain?")
  assert.equal(await page.evaluate(() => box()), "And of Spain?")
  // The app's screen is not closed by the old question going.
  assert.deepEqual(await states(page), [{type: "assist-state", state: "asking", text: "And of Spain?"}])
  assert.equal((await page.evaluate(() => pushed("quick"))).length, 1)
})

test("the channel stays open for the corrections after the answer, and for the answer after them", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "What's the capital of France?", {correcting: true})
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})
  await tick(page)
  assert.equal(await page.evaluate(() => channels.at(-1).left), false)
  await page.evaluate(() => channels.at(-1).says("corrections", {text: null, changes: []}))
  assert.equal(await page.evaluate(() => channels.at(-1).left), true)

  await dictate(page, "What's the capital of Spain?", {correcting: true})
  await page.evaluate(() => channels.at(-1).says("corrections", {text: null, changes: []}))
  assert.equal(await page.evaluate(() => channels.at(-1).left), false)
  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "Madrid."})
  await tick(page)
  assert.equal(await page.evaluate(() => channels.at(-1).left), true)
  assert.equal((await states(page)).at(-1).text, "Madrid.")
})

test("nothing is asked with the phone unlocked, the lane off, or an app too old to show an answer", {skip}, async t => {
  for (const [name, options, version] of [
    ["unlocked", {locked: false}, "0.5.0"],
    ["no word from the app", {locked: null}, "0.5.0"],
    ["lane off", {quick: false}, "0.5.0"],
    ["old app", {}, "0.4.0"],
    ["the assistant's app without quick answers", {}, "0.4.1"],
  ]) {
    const page = await open(t, {version})
    await dictate(page, "What's the capital of France?", options)
    assert.deepEqual(await page.evaluate(() => pushed("quick")), [], name)
    assert.deepEqual(
      await states(page),
      [{type: "assist-state", state: "sending", text: "What's the capital of France?"}],
      name,
    )
    assert.equal((await page.evaluate(() => told("unlock"))).length, 1, name)
    assert.equal(await page.evaluate(() => channels.at(-1).left), true, name)
  }
})

test("words that may not be the user's, and a draft, are never asked about", {skip}, async t => {
  const page = await open(t)
  await dictate(page, "Thank you.")
  assert.deepEqual(await page.evaluate(() => pushed("quick")), [])
  assert.equal((await states(page)).at(-1).state, "unsure")
  assert.equal(await page.evaluate(() => channels.at(-1).left), true)
  await fromApp(page, {type: "assist-discard"})

  await page.evaluate(() => (document.getElementById("message-body").value = "A draft"))
  await dictate(page, "What's the capital of France?")
  assert.deepEqual(await page.evaluate(() => pushed("quick")), [])
  assert.equal((await states(page)).at(-1).state, "draft")
})

// How the page stands: whether it keeps the screen on, and whether it
// holds off the reload after an update (stale_page.js).
const standing = async page => {
  await tick(page)
  return page.evaluate(() => ({screen: screenHeld(), busy: busy()}))
}

test("the screen stays on and a reload waits while the server decides and while the answer is read", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => {
    localStorage.setItem("joseph:read-aloud", "on")
    localStorage.setItem("joseph:read-aloud-device-voice", "on")
  })
  assert.deepEqual(await standing(page), {screen: 0, busy: false})
  await dictate(page, "How far is the moon?")
  assert.deepEqual(await standing(page), {screen: 1, busy: true}, "asking")

  await answers(page, "ok", {lane: "quick", kind: "answer", answer: "About 384,400 kilometres."})
  assert.deepEqual(await standing(page), {screen: 1, busy: true}, "about to be read")
  await fromApp(page, {type: "speech", id: "quick-answer", state: "start"})
  await fromApp(page, {type: "speech", id: "m-1", state: "done"})
  assert.deepEqual(await standing(page), {screen: 1, busy: true}, "being read")

  // The answer still shows, and "Ask Joseph" needs its question.
  await fromApp(page, {type: "speech", id: "quick-answer", state: "done"})
  assert.deepEqual(await standing(page), {screen: 0, busy: true}, "read")
  await fromApp(page, {type: "assist-discard"})
  assert.deepEqual(await standing(page), {screen: 0, busy: false}, "done with")
})

test("the screen is left alone again however a quick answer ends", {skip}, async t => {
  const page = await open(t)
  const ask = async () => {
    await dictate(page, "What's the capital of France?")
    assert.deepEqual(await standing(page), {screen: 1, busy: true})
  }
  const answer = () => answers(page, "ok", {lane: "quick", kind: "answer", answer: "Paris."})

  await t.test("an answer that is not read aloud", async () => {
    await ask()
    await answer()
    assert.deepEqual(await standing(page), {screen: 0, busy: true})
    await fromApp(page, {type: "screen-off"})
    assert.deepEqual(await standing(page), {screen: 0, busy: false})
  })

  await t.test("the server leaves it to Joseph", async () => {
    await ask()
    await answers(page, "ok", {lane: "unlock"})
    assert.deepEqual(await standing(page), {screen: 0, busy: true}, "waiting for the unlock")
    await fromApp(page, {type: "assist-discard"})
  })

  await t.test("the screen going off while the server decides", async () => {
    await ask()
    await fromApp(page, {type: "screen-off"})
    assert.deepEqual(await standing(page), {screen: 0, busy: false})
    await fromApp(page, {type: "assist-discard"})
  })

  await t.test("an answer that reached a phone locked again", async () => {
    await page.evaluate(() => {
    localStorage.setItem("joseph:read-aloud", "on")
    localStorage.setItem("joseph:read-aloud-device-voice", "on")
  })
    await ask()
    await answer()
    await fromApp(page, {type: "unlock-failed", answer: true})
    assert.deepEqual(await standing(page), {screen: 0, busy: false})
    await fromApp(page, {type: "assist-discard"})
  })

  await t.test("an unlock", async () => {
    await ask()
    await fromApp(page, {type: "unlocked", was: "locked"})
    assert.deepEqual(await standing(page), {screen: 0, busy: true}, "counting down")
    await page.click("[data-assist-send]")
    assert.deepEqual(await standing(page), {screen: 0, busy: false})
  })
})
