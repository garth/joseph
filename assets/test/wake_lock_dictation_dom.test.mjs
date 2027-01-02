// The screen is kept on while dictating (assets/js/wake_lock.js), with the
// real Dictation hook and push-to-talk in a browser, started by the button,
// a held key and the Android app's buttons, and ended every way. The
// server's socket, the microphone, the audio and the Wake Lock API are
// stood in for.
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

// The server's end of the dictation channel. `server` is the last one made.
const SOCKET = `
export function userSocket() {
  return {
    channel() {
      const handlers = {}
      const replies = () => {
        const answers = {}
        const push = {
          answers,
          receive(status, callback) { answers[status] = callback; return push },
        }
        return push
      }
      const channel = {
        pushed: [],
        on: (event, callback) => { handlers[event] = callback },
        onError: callback => { handlers.phx_error = callback },
        join() { channel.joinPush = replies(); return channel.joinPush },
        push(event) { channel.pushed.push(event); return replies() },
        leave() {},
        emit: (event, payload = {}) => handlers[event]?.(payload),
        ok: () => channel.joinPush.answers.ok({max_seconds: 600}),
      }
      window.server = channel
      return channel
    },
  }
}
`

// What the page needs of the browser, set up before its own scripts.
function stand({setting}) {
  if (setting) localStorage.setItem("joseph:keep-screen-on", "1")
  localStorage.setItem("joseph:ptt-key", "PageDown")
  window.locks = []
  window.refuse = false
  const lock = () => {
    const taken = new EventTarget()
    taken.released = false
    taken.release = async () => {
      taken.released = true
      taken.dispatchEvent(new Event("release"))
    }
    return taken
  }
  Object.defineProperty(Navigator.prototype, "wakeLock", {
    configurable: true,
    get: () => ({
      request: async () => {
        if (window.refuse) throw new DOMException("no", "NotAllowedError")
        const taken = lock()
        window.locks.push(taken)
        return taken
      },
    }),
  })
  window.denied = false
  Object.defineProperty(Navigator.prototype, "mediaDevices", {
    configurable: true,
    get: () => ({
      getUserMedia: async () => {
        if (window.denied) throw new DOMException("no", "NotAllowedError")
        const track = Object.assign(new EventTarget(), {
          readyState: "live",
          muted: false,
          enabled: true,
          stop() {},
        })
        return {getTracks: () => [track], getAudioTracks: () => [track]}
      },
    }),
  })
  window.AudioContext = class {
    state = "running"
    sampleRate = 48000
    destination = {}
    audioWorklet = {addModule: async () => {}}
    resume = async () => {}
    close = async () => {}
    createMediaStreamSource = () => ({connect() {}, disconnect() {}})
  }
  window.AudioWorkletNode = class {
    constructor() {
      window.worklet = this
      this.port = {postMessage() {}, onmessage: null}
    }
    connect() {}
    disconnect() {}
  }
  window.said = []
  window.JosephAndroid = {postMessage: text => said.push(JSON.parse(text))}
}

const PAGE = `<!doctype html>
<html><head></head><body>
<form id="message-form">
  <textarea id="message-body"></textarea>
  <p id="message-dictation-message" hidden></p>
</form>
<div id="message-dictation" data-box="message-body" data-message="message-dictation-message">
  <button type="button" id="message-mic" data-dictation-button>Dictate</button>
  <span data-dictation-status></span><span data-dictation-time></span>
</div>
<script type="module">
  const {Dictation} = await import("/js/dictation.js")
  const {pageAwake} = await import("/js/wake_lock.js")
  const {watchAndroid} = await import("/js/android.js")
  window.awake = pageAwake()
  watchAndroid()
  const hook = Object.create(Dictation)
  hook.el = document.getElementById("message-dictation")
  hook.pushEvent = (name, params, reply) => reply && reply({token: "token"})
  hook.mounted()
  window.hook = hook
  window.fromApp = message => window.JosephAndroid.onmessage({data: JSON.stringify(message)})
  window.ready = true
</script>
</body></html>`

async function open(t, {setting = false} = {}) {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  // An app recent enough to catch a headset's button (ptt.js).
  const context = await browser.newContext({userAgent: "Mozilla/5.0 JosephAndroid/0.3.1"})
  const page = await context.newPage()
  await page.addInitScript(stand, {setting})
  page.setDefaultTimeout(5_000)
  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    if (pathname === "/js/user_socket.js") return route.fulfill({contentType: "text/javascript", body: SOCKET})
    if (pathname.startsWith("/js/")) {
      const file = [join(js, pathname.slice(4)), join(js, pathname.slice(4) + ".js")].find(existsSync)
      if (file) return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.ready)
  return page
}

const state = page => page.evaluate(() => window.hook.state)
const held = page => page.evaluate(() => window.locks.filter(lock => !lock.released).length)
const reaches = (page, wanted) => page.waitForFunction(wanted => window.hook.state === wanted, wanted)

// Waits for the number of locks held: a lock is asked for and let go a
// moment after the dictation changes.
async function holds(page, count) {
  await page.waitForFunction(count => window.locks.filter(lock => !lock.released).length === count, count)
}

// Some audio, as the worklet sends it, so that a stop has something to send.
const speak = page =>
  page.evaluate(() => {
    window.server.ok()
    window.worklet.port.onmessage({data: {samples: new Float32Array(1600), level: 0.2, last: false}})
  })

async function tap(page) {
  await page.click("#message-mic")
  await reaches(page, "listening")
}

// Stops and waits until the audio has gone and the text is awaited.
async function stopAndSend(page) {
  await page.click("#message-mic")
  await page.waitForFunction(() => window.server.pushed.includes("stop"))
}

const text = page => page.evaluate(() => window.server.emit("final", {text: "hello", correcting: false}))

const visibility = (page, to) =>
  page.evaluate(to => {
    Object.defineProperty(document, "visibilityState", {value: to, configurable: true})
    document.dispatchEvent(new Event("visibilitychange"))
  }, to)

test("a tapped dictation holds the screen until its text has come", {skip}, async t => {
  const page = await open(t)
  assert.equal(await held(page), 0)
  await tap(page)
  await holds(page, 1)
  await speak(page)
  await stopAndSend(page)
  assert.equal(await state(page), "transcribing")
  assert.equal(await held(page), 1)
  await text(page)
  await holds(page, 0)
  assert.equal(await page.inputValue("#message-body"), "hello")
  // One lock from start to end.
  assert.equal(await page.evaluate(() => window.locks.length), 1)
})

test("held buttons and keys hold the screen too", {skip}, async t => {
  const page = await open(t)
  const ways = {
    "the microphone held": {
      down: async () => {
        await page.hover("#message-mic")
        await page.mouse.down()
      },
      // Past HOLD_MS in dictation.js.
      up: async () => {
        await page.waitForTimeout(400)
        await page.mouse.up()
      },
    },
    "a key held": {
      down: () => page.keyboard.down("PageDown"),
      up: () => page.keyboard.up("PageDown"),
    },
    "the app's headset button": {
      down: () => page.evaluate(() => window.fromApp({type: "ptt", source: "headset", down: true})),
      up: () => page.evaluate(() => window.fromApp({type: "ptt", source: "headset", down: false})),
    },
  }
  for (const [name, {down, up}] of Object.entries(ways)) {
    await t.test(name, async () => {
      await down()
      await reaches(page, "listening")
      await holds(page, 1)
      await speak(page)
      await up()
      await page.waitForFunction(() => window.server.pushed.includes("stop"))
      assert.equal(await held(page), 1)
      await text(page)
      await holds(page, 0)
    })
  }
})

test("a dictation cancelled or failed lets the screen go", {skip}, async t => {
  const page = await open(t)
  const endings = {
    "Escape while listening": () => page.keyboard.press("Escape"),
    "Escape while it waits for the text": async () => {
      await speak(page)
      await stopAndSend(page)
      assert.equal(await held(page), 1)
      await page.keyboard.press("Escape")
    },
    "an error from the server": () => page.evaluate(() => window.server.emit("error", {reason: "engine_failed"})),
    // A lost connection ends nothing: the recording waits for the next
    // one, and the screen with it (the next test). What ends it then lets
    // the screen go.
    "a recording discarded while its connection is away": async () => {
      await speak(page)
      await stopAndSend(page)
      await page.evaluate(() => window.server.emit("phx_error"))
      assert.equal(await state(page), "transcribing")
      assert.equal(await held(page), 1)
      await page.keyboard.press("Escape")
    },
    "a recording whose connection stayed away too long": async () => {
      await speak(page)
      await stopAndSend(page)
      await page.evaluate(() => window.server.emit("phx_error"))
      assert.equal(await held(page), 1)
      // Six minutes on, the next try finds the recording too old to keep.
      await page.evaluate(() => {
        const now = Date.now
        Date.now = () => now() + 6 * 60_000
        window.hook.retry()
        Date.now = now
      })
      assert.equal(await state(page), "error")
    },
  }
  for (const [name, end] of Object.entries(endings)) {
    await t.test(name, async () => {
      await tap(page)
      await holds(page, 1)
      await end()
      await holds(page, 0)
      assert.deepEqual(await page.evaluate(() => window.awake.reasons()), [])
    })
  }

  await t.test("the box going, as when LiveView draws another page", async () => {
    await tap(page)
    await holds(page, 1)
    await page.evaluate(() => window.hook.destroyed())
    await holds(page, 0)
    assert.deepEqual(await page.evaluate(() => window.awake.reasons()), [])
  })
})

test("a recording that waits for its connection holds the screen", {skip}, async t => {
  const page = await open(t)
  const losses = {
    "a lost connection": () => page.evaluate(() => {
      window.server.ok()
      window.server.emit("phx_error")
    }),
    "a join that times out": () => page.evaluate(() => window.server.joinPush.answers.timeout()),
  }
  for (const [name, lose] of Object.entries(losses)) {
    await t.test(name, async () => {
      await tap(page)
      await holds(page, 1)
      await lose()
      assert.equal(await state(page), "listening")
      await page.evaluate(() => new Promise(resolve => setTimeout(resolve, 50)))
      assert.equal(await held(page), 1)
      await page.keyboard.press("Escape")
      await holds(page, 0)
      assert.deepEqual(await page.evaluate(() => window.awake.reasons()), [])
    })
  }
})

test("the setting and a dictation each hold the screen on their own", {skip}, async t => {
  const page = await open(t, {setting: true})
  await holds(page, 1)
  await tap(page)
  // Switched off mid-dictation: the dictation still holds it.
  await page.evaluate(() => window.awake.set(false))
  assert.equal(await held(page), 1)
  // And on again, after which the dictation's end leaves it.
  await page.evaluate(() => window.awake.set(true))
  await page.keyboard.press("Escape")
  await reaches(page, "idle")
  await page.evaluate(() => new Promise(resolve => setTimeout(resolve, 20)))
  assert.equal(await held(page), 1)
  assert.deepEqual(await page.evaluate(() => window.awake.reasons()), [])
  assert.equal(await page.evaluate(() => window.locks.length), 1)
})

test("a hidden page lets go, and takes the lock again if the dictation goes on", {skip}, async t => {
  const page = await open(t)
  await tap(page)
  await holds(page, 1)
  await visibility(page, "hidden")
  await holds(page, 0)
  // Without a touch screen the recording goes on out of sight.
  assert.equal(await state(page), "listening")
  await visibility(page, "visible")
  await holds(page, 1)
  await page.keyboard.press("Escape")
  await holds(page, 0)
  await visibility(page, "hidden")
  await visibility(page, "visible")
  assert.equal(await held(page), 0)
})

test("a refused lock leaves dictation as it was, and says nothing", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => (window.refuse = true))
  await tap(page)
  assert.deepEqual(await page.evaluate(() => window.awake.reasons()), ["dictation"])
  assert.equal(await page.evaluate(() => window.awake.state()), "off")
  assert.equal(await page.isHidden("#message-dictation-message"), true)
  await speak(page)
  await stopAndSend(page)
  await text(page)
  await reaches(page, "idle")
  assert.equal(await page.inputValue("#message-body"), "hello")
  assert.equal(await page.isHidden("#message-dictation-message"), true)
})

test("a microphone that is not allowed leaves no reason behind", {skip}, async t => {
  const page = await open(t)
  // A dictation that works holds the screen.
  await tap(page)
  await holds(page, 1)
  await page.keyboard.press("Escape")
  await holds(page, 0)
  await page.evaluate(() => {
    window.denied = true
    // Forget the stream kept from that one, so the browser is asked again.
    window.dispatchEvent(new Event("pagehide"))
    window.dispatchEvent(new Event("pageshow"))
  })
  await page.click("#message-mic")
  await reaches(page, "error")
  assert.equal(await held(page), 0)
  assert.deepEqual(await page.evaluate(() => window.awake.reasons()), [])
})
