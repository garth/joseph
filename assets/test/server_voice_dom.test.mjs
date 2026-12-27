// The server's voice in a real browser (assets/js/server_voice.js with
// read_aloud.js): the sound the test's server makes is played with Web
// Audio, or handed to a stand-in for the Android app, and the test reads
// what the page asked for, played and told the app.
//
// The server's answer to each piece of text is a tone, as long as the test
// says, and an analyser on the page's output shows whether it is heard.
//
// It needs playwright-core in dev/screenshots/node_modules and a Chromium,
// as read_aloud_dom.test.mjs does, and is skipped, saying why, without.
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
      .find(path => existsSync(path)) ?? null
  )
}

const chrome = chromiumPath()
const skip = !existsSync(driver)
  ? "playwright-core is not installed in dev/screenshots"
  : !chrome
    ? "no Chromium found; set CHROMIUM_PATH"
    : false

const ORIGIN = "http://joseph.test"
const app = version => `Mozilla/5.0 (Linux; Android 17; Pixel 7) Chrome/140 Mobile Safari/537.36 JosephAndroid/${version}`

const page = ({voice}) => `<!doctype html>
<html lang="en"><head>
<meta name="csrf-token" content="the-token">
${voice ? '<meta name="joseph-speech" content="on">' : ""}
</head><body>
<div id="messages" data-filter="all"></div>
<div id="read-aloud" hidden data-messages="messages">
  <p id="read-aloud-notice" data-read-aloud-notice role="status"></p>
  <button type="button" id="read-aloud-stop" data-read-aloud-stop>Stop reading</button>
</div>
<section id="settings-read-aloud" data-voice="Northern English Male">
  <input type="checkbox" id="settings-read-aloud-on" data-read-aloud-on>
  <input type="checkbox" id="settings-read-aloud-device" data-read-aloud-device>
  <button type="button" id="settings-read-aloud-try" data-read-aloud-try>Hear the voice</button>
  <p id="settings-read-aloud-state" data-read-aloud-state></p>
</section>
<script type="module">
  window.said = []
  window.spoken = []
  if (navigator.userAgent.includes("JosephAndroid")) {
    window.JosephAndroid = {postMessage: text => said.push(JSON.parse(text))}
  }
  Object.defineProperty(window, "speechSynthesis", {
    configurable: true,
    value: {
      speak: u => { spoken.push(u.text); setTimeout(() => u.onend && u.onend({}), 10) },
      cancel: () => {},
      getVoices: () => [{name: "Test GB", lang: "en-GB", localService: true}],
      addEventListener: () => {},
      removeEventListener: () => {},
    },
  })
  window.SpeechSynthesisUtterance = class { constructor(text) { this.text = text } }

  // Listens to whatever the page plays.
  const connect = AudioNode.prototype.connect
  window.contexts = new Set()
  AudioNode.prototype.connect = function (to, ...rest) {
    if (to === this.context.destination && !(this instanceof AnalyserNode)) {
      const ear = (this.context.ear ??= this.context.createAnalyser())
      contexts.add(this.context)
      connect.call(this, ear)
    }
    return connect.call(this, to, ...rest)
  }
  window.loudness = () => {
    let loudest = 0
    for (const {ear} of contexts) {
      const samples = new Float32Array(ear.fftSize)
      ear.getFloatTimeDomainData(samples)
      loudest = Math.max(loudest, ...samples.map(Math.abs))
    }
    return loudest
  }

  const {ReadAloud, ReadAloudSetting, speaker, readAnswer, stopAnswer} = await import("/js/read_aloud.js")
  const {watchAndroid} = await import("/js/android.js")
  watchAndroid()
  const mount = (hook, id) => {
    const made = Object.create(hook)
    made.el = document.getElementById(id)
    made.mounted()
    return made
  }
  mount(ReadAloud, "read-aloud")
  window.setting = mount(ReadAloudSetting, "settings-read-aloud")
  Object.assign(window, {speaker, readAnswer, stopAnswer})
  window.add = (seq, html) => {
    const item = document.createElement("div")
    item.id = "messages-" + seq
    item.innerHTML = '<div class="markdown">' + html + "</div>"
    document.getElementById("messages").append(item)
  }
  window.fromApp = message => window.JosephAndroid.onmessage({data: JSON.stringify(message)})
  window.dictation = state => window.dispatchEvent(new CustomEvent("joseph:dictation", {detail: {state}}))
  const shown = id => { const el = document.getElementById(id); return Boolean(el.offsetParent) && el.textContent !== "" }
  window.state = () => ({
    said: said.slice(),
    spoken: spoken.slice(),
    speaking: speaker.speaking(),
    stop: shown("read-aloud-stop"),
    notice: shown("read-aloud-notice") ? document.getElementById("read-aloud-notice").textContent : null,
    setting: document.getElementById("settings-read-aloud-state").textContent,
  })
  window.ready = true
</script>
</body></html>`

// A tone of so many seconds, as a WAV file.
function tone(seconds) {
  const rate = 22050
  const count = Math.round(rate * seconds)
  const file = Buffer.alloc(44 + count * 2)
  file.write("RIFF", 0)
  file.writeUInt32LE(file.length - 8, 4)
  file.write("WAVEfmt ", 8)
  file.writeUInt32LE(16, 16)
  file.writeUInt16LE(1, 20)
  file.writeUInt16LE(1, 22)
  file.writeUInt32LE(rate, 24)
  file.writeUInt32LE(rate * 2, 28)
  file.writeUInt16LE(2, 32)
  file.writeUInt16LE(16, 34)
  file.write("data", 36)
  file.writeUInt32LE(count * 2, 40)
  for (let i = 0; i < count; i++) file.writeInt16LE(Math.round(12000 * Math.sin((2 * Math.PI * 440 * i) / rate)), 44 + i * 2)
  return file
}

async function open(t, {version = null, voice = true, on = true, device = false, locked = false, seconds = 0.3} = {}) {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({
    executablePath: chrome,
    args: ["--autoplay-policy=no-user-gesture-required"],
  })
  t.after(() => browser.close())
  const view = await browser.newPage(version ? {userAgent: app(version)} : {})
  view.setDefaultTimeout(5_000)
  const asked = []
  // What the server answers: a status and an error, or null for a tone.
  const server = {refuse: null}
  await view.route(`${ORIGIN}/**`, route => {
    const request = route.request()
    const {pathname} = new URL(request.url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: page({voice})})
    if (pathname === "/speech") {
      asked.push({text: request.postDataJSON().text, token: request.headers()["x-csrf-token"], method: request.method()})
      const refusal = server.refuse && server.refuse(asked.at(-1).text)
      if (refusal) return route.fulfill({status: refusal[0], contentType: "application/json", body: JSON.stringify({error: refusal[1]})})
      return route.fulfill({contentType: "audio/wav", body: tone(seconds)})
    }
    const file = join(js, pathname.slice(4))
    if (pathname.startsWith("/js/") && existsSync(file)) {
      return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  await view.addInitScript(
    ([on, device]) => {
      if (on) localStorage.setItem("joseph:read-aloud", "on")
      if (device) localStorage.setItem("joseph:read-aloud-device-voice", "on")
    },
    [on, device],
  )
  // Locked, there is no sound until the user has touched the page, as in
  // any browser. Chromium's own rule cannot be used, because Playwright's
  // evaluate counts as a touch.
  if (locked) {
    await view.addInitScript(() => {
      let touched = false
      window.addEventListener("pointerup", () => (touched = true), {capture: true})
      const Real = window.AudioContext
      window.AudioContext = class extends Real {
        constructor() {
          super()
          super.suspend()
        }
        resume() {
          return touched ? super.resume() : new Promise(() => {})
        }
      }
    })
  }
  await view.goto(`${ORIGIN}/`)
  await view.waitForFunction(() => window.ready)
  const state = () => view.evaluate(() => window.state())
  const until = (check, arg) => view.waitForFunction(check, arg)
  const add = (seq, html) => view.evaluate(([s, h]) => window.add(s, h), [seq, html])
  return {view, asked, server, state, until, add}
}

const LONG = "<p>The first sentence is about this long. Here is a second one. And a third.</p><pre><code>mix test</code></pre>"

test("a reply is played in the server's voice, and never in the browser's", {skip}, async t => {
  const {view, asked, state, until, add} = await open(t)
  assert.equal((await state()).setting, "Read by the server, in the voice Northern English Male.")
  await add(1, LONG)
  await until(() => window.loudness() > 0.1)
  assert.equal((await state()).stop, true)
  await until(() => !window.speaker.speaking())
  assert.deepEqual(asked, [
    {text: "The first sentence is about this long.", token: "the-token", method: "POST"},
    {text: "Here is a second one. And a third.", token: "the-token", method: "POST"},
  ])
  const now = await state()
  assert.equal(now.stop, false)
  assert.equal(now.notice, null)
  assert.deepEqual(now.spoken, [])

  await t.test("Hear the voice uses it too", async () => {
    await view.click("#settings-read-aloud-try")
    await until(() => window.loudness() > 0.1)
    assert.equal(asked.at(-1).text, "This is how Joseph's replies will sound.")
    await until(() => !window.speaker.speaking())
    assert.deepEqual((await state()).spoken, [])
  })

  await t.test("the settings follow a change of voice", async () => {
    await view.evaluate(() => {
      window.setting.el.dataset.voice = "Alba"
      window.setting.updated()
    })
    assert.equal((await state()).setting, "Read by the server, in the voice Alba.")
  })
})

test("a reading stops at once for the button, Escape and the microphone", {skip}, async t => {
  const {view, asked, state, until, add} = await open(t, {seconds: 20})
  const stops = {
    button: () => view.click("#read-aloud-stop"),
    escape: () => view.keyboard.press("Escape"),
    microphone: () => view.evaluate(() => window.dictation("starting")),
  }
  let seq = 0
  for (const [name, stop] of Object.entries(stops)) {
    await add(++seq, LONG)
    await until(() => window.loudness() > 0.1)
    await stop()
    assert.equal((await state()).speaking, false, name)
    await until(() => window.loudness() < 0.001)
    assert.equal((await state()).stop, false, name)
  }
  // What comes while the microphone is open waits, unmade, until it closes.
  const before = asked.length
  await add(++seq, "<p>This one waits for the microphone.</p>")
  await view.waitForTimeout(100)
  assert.equal(asked.length, before)
  await view.evaluate(() => window.dictation("idle"))
  await until(() => window.loudness() > 0.1)
  assert.equal(asked.at(-1).text, "This one waits for the microphone.")
})

test("a server that cannot make the speech is said so, and the browser's voice stays silent", {skip}, async t => {
  const {view, server, state, until, add} = await open(t)
  server.refuse = () => [503, "off"]
  await add(1, LONG)
  await until(() => window.state().notice)
  let now = await state()
  assert.equal(now.notice, "Not read aloud: no voice is set up on the server.")
  assert.equal(now.stop, false)
  assert.equal(now.speaking, false)
  assert.deepEqual(now.spoken, [])

  // The middle of a reply: what was made is heard first.
  server.refuse = text => (text.startsWith("Here") ? [413, "too_long"] : null)
  await add(2, LONG)
  await until(() => /^The rest is not read aloud: a part/.test(window.state().notice))
  await until(() => !window.speaker.speaking())
  now = await state()
  assert.deepEqual(now.spoken, [])

  await t.test("the settings show it as well", async () => {
    server.refuse = () => [503, "off"]
    await view.click("#settings-read-aloud-try")
    await until(() => window.state().setting === "Not read aloud: no voice is set up on the server.")
  })
})

test("with the user's leave, the browser's voice reads what the server could not", {skip}, async t => {
  const {server, state, until, add} = await open(t, {device: true})
  await add(1, LONG)
  await until(() => window.loudness() > 0.1)
  await until(() => !window.speaker.speaking())
  assert.deepEqual((await state()).spoken, [], "the server's voice comes first")
  server.refuse = text => (text.startsWith("Here") ? [503, "off"] : null)
  await add(2, LONG)
  await until(() => window.spoken.length > 0)
  assert.deepEqual((await state()).spoken, ["Here is a second one. And a third."])
  assert.match((await state()).notice, /this device's own voice/)
  await until(() => !window.speaker.speaking())
})

test("with no voice on the server nothing is read until the user turns the device's on", {skip}, async t => {
  const {view, asked, state, until, add} = await open(t, {voice: false})
  assert.match((await state()).setting, /^No voice is set up on the server/)
  assert.equal(await view.isDisabled("#settings-read-aloud-try"), true)
  assert.equal(await view.isChecked("#settings-read-aloud-device"), false)
  await add(1, "<p>Not read.</p>")
  await until(() => window.state().notice === "Not read aloud: no voice is set up on the server.")
  assert.deepEqual((await state()).spoken, [])

  await view.check("#settings-read-aloud-device")
  assert.equal((await state()).setting, "Read by this browser's voice Test GB (en-GB).")
  await add(2, "<p>Read here.</p>")
  await until(() => window.spoken.length > 0)
  assert.deepEqual((await state()).spoken, ["Read here."])
  assert.deepEqual(asked, [])
})

test("a browser that holds the sound back says so, and a tap lets it go", {skip}, async t => {
  const {view, state, until, add} = await open(t, {locked: true})
  await add(1, LONG)
  await until(() => window.state().notice)
  assert.match((await state()).notice, /Tap the page to hear it/)
  assert.equal((await state()).stop, true)
  await view.click("body", {position: {x: 5, y: 5}})
  await until(() => window.loudness() > 0.1)
  await until(() => !window.speaker.speaking())
})

test("the Android app is given the pieces to play", {skip}, async t => {
  const {view, asked, state, until, add} = await open(t, {version: "0.6.0"})
  const fromApp = message => view.evaluate(m => window.fromApp(m), message)
  const plays = async () => (await state()).said.filter(m => m.type.startsWith("play") || m.type.startsWith("speak"))
  const clear = () => view.evaluate(() => (said.length = 0))
  await clear()
  await add(1, LONG)
  await until(() => said.some(m => m.type === "play-end"))
  const [start, one, two, end] = await plays()
  const {id} = start
  assert.deepEqual(start, {type: "play-start", id})
  assert.deepEqual({...one, audio: null}, {type: "play", id, index: 0, audio: null})
  assert.deepEqual(Buffer.from(one.audio, "base64"), tone(0.3))
  assert.equal(two.index, 1)
  assert.deepEqual(end, {type: "play-end", id})
  assert.equal(await view.evaluate(() => contexts.size), 0, "the page makes no sound itself")
  await fromApp({type: "speech", id, state: "start"})
  assert.equal((await state()).stop, true)
  await fromApp({type: "speech", id, state: "done"})
  assert.equal((await state()).stop, false)

  await t.test("a long reply is made as it is heard", async () => {
    const paragraph = "This sentence makes the paragraph a good deal longer than it was. ".repeat(4)
    const before = asked.length
    await add(2, `<p>${paragraph}</p>`.repeat(8))
    await until(n => said.filter(m => m.type === "play").length >= n, 2 + 4)
    await view.waitForTimeout(100)
    assert.equal(asked.length - before, 4)
    const {id} = (await plays()).at(-1)
    await fromApp({type: "play-piece", id, index: 1})
    await until(n => said.filter(m => m.type === "play").length >= n, 2 + 5)
    assert.equal(asked.length - before, 5)

    await clear()
    await view.click("#read-aloud-stop")
    assert.deepEqual(await plays(), [{type: "speak-stop"}, {type: "speak-stop", due: true}])
  })

  await t.test("a reading the app refuses, as on a locked phone, is over", async () => {
    await clear()
    await view.evaluate(async html => {
      window.add(3, html)
      await Promise.resolve()
      window.fromApp({type: "speech", id: said.at(-1).id, state: "stopped"})
    }, LONG)
    await view.waitForTimeout(100)
    assert.equal((await state()).speaking, false)
    assert.deepEqual((await plays()).map(m => m.type), ["play-start"])
  })

  await t.test("a failure is told to the app, with nothing for the phone's voice", async () => {
    await clear()
    await view.evaluate(() => (window.fetch = async () => new Response('{"error":"off"}', {status: 503, headers: {"content-type": "application/json"}})))
    await add(4, LONG)
    await until(() => said.some(m => m.type === "play-end"))
    const {id} = (await plays())[0]
    assert.deepEqual((await plays()).at(-1), {type: "play-end", id, failed: true})
    await fromApp({type: "speech", id, state: "done"})
    await clear()
    await view.check("#settings-read-aloud-device")
    await add(5, "<p>For the phone.</p>")
    await until(() => said.some(m => m.type === "play-end"))
    assert.deepEqual((await plays()).at(-1).rest, ["For the phone."])
  })
})

test("an app too old to play it reads nothing and is asked to update", {skip}, async t => {
  const {asked, state, until, add} = await open(t, {version: "0.5.0"})
  assert.match((await state()).setting, /^Update the Joseph app/)
  await add(1, LONG)
  await until(() => window.state().notice)
  const now = await state()
  assert.match(now.notice, /update the Joseph app/)
  assert.deepEqual(asked, [])
  assert.ok(!now.said.some(m => m.type === "speak" || m.type.startsWith("play")))
})
