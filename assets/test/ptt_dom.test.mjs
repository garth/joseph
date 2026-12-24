// Push-to-talk (assets/js/ptt.js) in a real browser, with real key
// events: the held key presses and releases once whatever the keyboard
// repeats, never reaches the box or anything else on the page, follows the
// key chosen in the settings section, and counts as let go when the page
// is hidden. A stand-in for the Dictation hook records what it is told,
// and a stand-in for the Android app checks the `ptt` messages and which
// key the page asks the app to catch.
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

// A message box with its microphone's hook stood in for, a terminal that
// records every key it hears, and the settings section as
// JosephWeb.SettingsComponent draws it.
const PAGE = `<!doctype html>
<html><head></head><body>
<form id="message-form"><textarea id="message-body"></textarea></form>
<div id="message-dictation"></div>
<div id="terminal" tabindex="0"></div>
<dialog id="modal"><button id="modal-button">OK</button></dialog>
<section id="push-to-talk">
  <select id="push-to-talk-key" data-ptt-key></select>
  <button type="button" id="push-to-talk-other" data-ptt-other>Use another key</button>
  <p id="push-to-talk-state" data-ptt-state></p>
</section>
<script type="module">
  window.seen = []
  window.said = []
  window.calls = []
  // The app's end of the bridge, when a test asks for one.
  if (location.search.includes("app")) {
    window.JosephAndroid = {postMessage: text => said.push(JSON.parse(text))}
  }
  document.addEventListener("keydown", e => seen.push("down:" + e.key))
  document.addEventListener("keyup", e => seen.push("up:" + e.key))
  document.getElementById("message-body").addEventListener("input", e => seen.push("input"))

  const {holdMounted, holdDestroyed, PushToTalkSetting} = await import("/js/ptt.js")
  const {watchAndroid} = await import("/js/android.js")
  window.viewers = (await import("/js/viewers.js")).viewers
  watchAndroid()
  const hook = {
    el: document.getElementById("message-dictation"),
    box: () => document.getElementById("message-body"),
    holdDown: source => calls.push("down:" + source),
    holdUp: source => calls.push("up:" + source),
  }
  window.mount = () => holdMounted(hook)
  window.unmount = () => holdDestroyed(hook)
  window.fromApp = message => window.JosephAndroid.onmessage({data: JSON.stringify(message)})
  window.mount()
  // The message box's own hook, when a test asks for it: it sends on
  // Ctrl+Enter.
  if (location.search.includes("composer")) {
    const {Composer} = await import("/js/hooks.js")
    const composer = Object.create(Composer)
    composer.el = document.getElementById("message-body")
    composer.handleEvent = () => {}
    composer.pushEvent = () => {}
    composer.mounted()
    document.getElementById("message-form").addEventListener("submit", e => {
      e.preventDefault()
      seen.push("submit")
    })
  }
  const setting = Object.create(PushToTalkSetting)
  setting.el = document.getElementById("push-to-talk")
  setting.mounted()
  window.setting = setting
  window.state = () => ({
    seen: seen.slice(),
    calls: calls.slice(),
    said: said.slice(),
    box: document.getElementById("message-body").value,
    options: [...document.querySelectorAll("#push-to-talk-key option")].map(o => o.value),
    labels: [...document.querySelectorAll("#push-to-talk-key option")].map(o => o.textContent),
    chosen: document.getElementById("push-to-talk-key").value,
    text: document.getElementById("push-to-talk-state").textContent,
    stored: localStorage.getItem("joseph:ptt-key"),
  })
  window.clear = () => { seen.length = 0; calls.length = 0; said.length = 0 }
  window.ready = true
</script>
</body></html>`

// `agent` is the browser's name for itself, `init` a script run before
// the page's own, with `arg`, and `key` the key chosen before the page
// opens.
async function open(t, query = "", {mac = false, agent, init, arg, key} = {}) {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const context = await browser.newContext(agent ? {userAgent: agent} : {})
  const page = await context.newPage()
  if (mac) await page.addInitScript(() => Object.defineProperty(Navigator.prototype, "platform", {get: () => "MacIntel"}))
  if (init) await page.addInitScript(init, arg)
  if (key) await page.addInitScript(key => localStorage.setItem("joseph:ptt-key", key), key)
  page.setDefaultTimeout(5_000)
  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    if (pathname.startsWith("/js/")) {
      // hooks.js names some of its imports without .js.
      const file = [join(js, pathname.slice(4)), join(js, pathname.slice(4) + ".js")].find(existsSync)
      if (file) return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  await page.goto(`${ORIGIN}/${query}`)
  await page.waitForFunction(() => window.ready)
  return page
}

// Playwright's keyboard has no F13 and cannot tell the right-hand
// modifiers from the left, so keys are sent through the DevTools protocol,
// as a real key's events, repeats marked as the keyboard marks them. Each
// is named by its code.
const KEY = {
  F13: {key: "F13", windowsVirtualKeyCode: 124},
  PageDown: {key: "PageDown", windowsVirtualKeyCode: 34},
  ControlRight: {key: "Control", windowsVirtualKeyCode: 17, location: 2},
  ControlLeft: {key: "Control", windowsVirtualKeyCode: 17, location: 1},
  AltRight: {key: "Alt", windowsVirtualKeyCode: 18, location: 2},
  KeyC: {key: "c", windowsVirtualKeyCode: 67},
  ShiftLeft: {key: "Shift", windowsVirtualKeyCode: 16, location: 1},
  Enter: {key: "Enter", windowsVirtualKeyCode: 13},
}
// The DevTools protocol's bits for the modifiers held with a key.
const CTRL = 2
const SHIFT = 8
async function keys(page) {
  const cdp = await page.context().newCDPSession(page)
  const send = (type, code, autoRepeat = false, modifiers = 0) =>
    cdp.send("Input.dispatchKeyEvent", {type, code, ...KEY[code], autoRepeat, modifiers})
  return {
    down: (key, repeat = false, modifiers = 0) => send("rawKeyDown", key, repeat, modifiers),
    up: (key, modifiers = 0) => send("keyUp", key, false, modifiers),
  }
}

// Longer than MODIFIER_HOLD_MS in ptt.js, the time a right-hand modifier
// must be held alone before it counts.
const HELD = 400

test("with nothing chosen push-to-talk is off, and Right Control is only suggested", {skip}, async t => {
  const page = await open(t)
  const keyboard = await keys(page)
  let now = await page.evaluate(() => window.state())
  assert.equal(now.stored, null)
  assert.equal(now.chosen, "off")
  assert.ok(now.labels.includes("Right Control (suggested)"))
  assert.match(now.text, /off/)
  await page.focus("#message-body")
  await page.evaluate(() => window.clear())
  await keyboard.down("ControlRight")
  await page.waitForTimeout(HELD)
  await keyboard.up("ControlRight")
  now = await page.evaluate(() => window.state())
  assert.deepEqual(now.calls, [])
  assert.deepEqual(now.seen, ["down:Control", "up:Control"])
})

test("push-to-talk from a key in a browser", {skip}, async t => {
  const page = await open(t, "", {key: "ControlRight"})
  const state = () => page.evaluate(() => window.state())
  const clear = () => page.evaluate(() => window.clear())
  const keyboard = await keys(page)

  await t.test("the settings offer the keys a browser hears, with Right Control chosen", async () => {
    const now = await state()
    assert.equal(now.chosen, "ControlRight")
    assert.ok(now.options.includes("off"))
    assert.ok(now.options.includes("AltRight"))
    assert.ok(now.options.includes("F13"))
    assert.ok(now.options.includes("PageDown"))
    assert.ok(now.labels.includes("Right Control (suggested)"))
    // Windows opens the Start menu when its key is let go.
    assert.ok(!now.options.includes("MetaRight"))
    // The volume keys never reach a browser's page.
    assert.ok(!now.options.includes("VolumeDown"))
    assert.match(now.text, /Hold Right Control to dictate/)
  })

  await t.test("holding Right Control alone a moment presses once and letting go releases once", async () => {
    await page.focus("#message-body")
    await clear()
    await keyboard.down("ControlRight")
    assert.deepEqual((await state()).calls, [])
    await page.waitForTimeout(HELD)
    await keyboard.down("ControlRight", true)
    await keyboard.down("ControlRight", true)
    await keyboard.up("ControlRight")
    const now = await state()
    assert.deepEqual(now.calls, ["down:key", "up:key"])
    // Not even the page's own listeners heard it, so the terminal would not.
    assert.deepEqual(now.seen, [])
  })

  await t.test("Right Control tapped and let go at once is nothing", async () => {
    await clear()
    await keyboard.down("ControlRight")
    await keyboard.up("ControlRight")
    await page.waitForTimeout(HELD)
    assert.deepEqual((await state()).calls, [])
  })

  await t.test("Right Control with another key is a shortcut, and the key reaches the page", async () => {
    // Right Control+C in the terminal.
    await page.focus("#terminal")
    await clear()
    await keyboard.down("ControlRight")
    await keyboard.down("KeyC", false, CTRL)
    await keyboard.up("KeyC", CTRL)
    await page.waitForTimeout(HELD)
    await keyboard.up("ControlRight")
    const now = await state()
    assert.deepEqual(now.calls, [])
    assert.deepEqual(now.seen, ["down:c", "up:c"])
  })

  await t.test("Right Control with a click is a shortcut too", async () => {
    await clear()
    await keyboard.down("ControlRight")
    await page.click("#message-body", {modifiers: ["Control"]})
    await page.waitForTimeout(HELD)
    await keyboard.up("ControlRight")
    assert.deepEqual((await state()).calls, [])
  })

  await t.test("Right Control pressed while another modifier is held is a shortcut", async () => {
    // Review of #229, finding 6: Shift held first, then Right Control,
    // started a dictation, since only keys pressed after it counted.
    await page.focus("#message-body")
    await clear()
    await keyboard.down("ShiftLeft", false, SHIFT)
    await keyboard.down("ControlRight", false, SHIFT | CTRL)
    await page.waitForTimeout(HELD)
    await keyboard.up("ControlRight", SHIFT)
    await keyboard.up("ShiftLeft")
    let now = await state()
    assert.deepEqual(now.calls, [])
    assert.deepEqual(now.seen, ["down:Shift", "up:Shift"])

    // Left Control sets the same flag as Right Control, so the page
    // remembers which side went down.
    await clear()
    await keyboard.down("ControlLeft", false, CTRL)
    await keyboard.down("ControlRight", false, CTRL)
    await page.waitForTimeout(HELD)
    await keyboard.up("ControlRight", CTRL)
    await keyboard.up("ControlLeft")
    now = await state()
    assert.deepEqual(now.calls, [])

    // Held alone afterwards, it presses again.
    await clear()
    await keyboard.down("ControlRight")
    await page.waitForTimeout(HELD)
    await keyboard.up("ControlRight")
    assert.deepEqual((await state()).calls, ["down:key", "up:key"])
  })

  await t.test("Left Control is left for shortcuts", async () => {
    await clear()
    await keyboard.down("ControlLeft")
    await keyboard.up("ControlLeft")
    const now = await state()
    assert.deepEqual(now.calls, [])
    assert.deepEqual(now.seen, ["down:Control", "up:Control"])
  })

  await t.test("other keys still type", async () => {
    await clear()
    await page.keyboard.type("hi")
    const now = await state()
    assert.equal(now.box, "hi")
    assert.deepEqual(now.calls, [])
    assert.ok(now.seen.includes("down:h"))
  })

  await t.test("the key chosen in the settings is the one that holds", async () => {
    await page.selectOption("#push-to-talk-key", "PageDown")
    await page.focus("#message-body")
    await clear()
    await keyboard.down("F13")
    await keyboard.up("F13")
    await page.keyboard.down("PageDown")
    await page.keyboard.up("PageDown")
    const now = await state()
    assert.equal(now.stored, "PageDown")
    assert.deepEqual(now.calls, ["down:key", "up:key"])
    assert.deepEqual(now.seen, ["down:F13", "up:F13"])
  })

  await t.test("another key can be chosen by pressing it, but never Enter or Space", async () => {
    await page.click("#push-to-talk-other")
    assert.match((await state()).text, /Press the key/)
    await clear()
    await page.keyboard.press("Enter")
    await page.keyboard.press(" ")
    await page.keyboard.press("x")
    assert.match((await state()).text, /Press the key/)
    await page.keyboard.press("F9")
    const now = await state()
    assert.equal(now.stored, "F9")
    assert.equal(now.chosen, "F9")
    assert.ok(now.options.includes("F9"))
    // The key that was taken went no further.
    assert.ok(!now.seen.includes("down:F9"))
  })

  await t.test("a right-hand modifier pressed is taken by its side, a left-hand one never", async () => {
    await page.click("#push-to-talk-other")
    await clear()
    await keyboard.down("ControlLeft")
    await keyboard.up("ControlLeft")
    assert.match((await state()).text, /Press the key/)
    await keyboard.down("AltRight")
    await keyboard.up("AltRight")
    const now = await state()
    assert.equal(now.stored, "AltRight")
    assert.equal(now.chosen, "AltRight")
    assert.match(now.text, /Hold Right Alt to dictate/)
  })

  await t.test("off turns it off", async () => {
    await page.selectOption("#push-to-talk-key", "off")
    await clear()
    await page.keyboard.press("F9")
    const now = await state()
    assert.deepEqual(now.calls, [])
    assert.match(now.text, /off/)
  })

  await t.test("the page going out of sight while the key is held lets go", async () => {
    await page.selectOption("#push-to-talk-key", "F13")
    await page.focus("#message-body")
    await clear()
    await keyboard.down("F13")
    await page.evaluate(() => {
      Object.defineProperty(document, "visibilityState", {value: "hidden", configurable: true})
      document.dispatchEvent(new Event("visibilitychange"))
    })
    assert.deepEqual((await state()).calls, ["down:key", "up:key"])
    // The keyup that may still come does not release a second time.
    await keyboard.up("F13")
    assert.deepEqual((await state()).calls, ["down:key", "up:key"])
  })

  await t.test("with no message box on the page the key passes", async () => {
    await page.evaluate(() => {
      Object.defineProperty(document, "visibilityState", {value: "visible", configurable: true})
      window.unmount()
    })
    await clear()
    await keyboard.down("F13")
    await keyboard.up("F13")
    const now = await state()
    assert.deepEqual(now.calls, [])
    assert.deepEqual(now.seen, ["down:F13", "up:F13"])
  })

  await t.test("a key let go while no message box is there can press again", async () => {
    await page.evaluate(() => window.mount())
    await page.focus("#message-body")
    await clear()
    await keyboard.down("F13")
    // The box goes (LiveView draws another page) and the key comes up
    // before the next box is there.
    await page.evaluate(() => window.unmount())
    await keyboard.up("F13")
    await page.evaluate(() => window.mount())
    await keyboard.down("F13")
    await keyboard.up("F13")
    const now = await state()
    assert.deepEqual(now.calls, ["down:key", "down:key", "up:key"])
    // The keyup was still ours, though no box was there to hear it.
    assert.deepEqual(now.seen, [])
  })

  await t.test("a modal dialog open over the page lets the key through", async () => {
    await page.evaluate(() => document.getElementById("modal").showModal())
    await clear()
    await keyboard.down("F13")
    // Review of #229, finding 10: the repeats after the first, and the
    // keyup, were swallowed.
    await keyboard.down("F13", true)
    await keyboard.down("F13", true)
    await keyboard.up("F13")
    const now = await state()
    assert.deepEqual(now.calls, [])
    assert.deepEqual(now.seen, ["down:F13", "down:F13", "down:F13", "up:F13"])
    await page.evaluate(() => document.getElementById("modal").close())
  })

  await t.test("an overlay or a viewer open over the page lets the key through", async () => {
    // The header's overlays, the viewers and the phone's menu say on the
    // viewers stack (viewers.js) when they open.
    await page.evaluate(() => {
      window.layer = {close() {}}
      window.viewers.opened(window.layer)
    })
    await page.focus("#message-body")
    await clear()
    await keyboard.down("F13")
    await keyboard.up("F13")
    assert.deepEqual((await state()).calls, [])
    await page.evaluate(() => window.viewers.closed(window.layer))
    await clear()
    await keyboard.down("F13")
    await keyboard.up("F13")
    assert.deepEqual((await state()).calls, ["down:key", "up:key"])
  })

  await t.test("a key event a script made up is not a press", async () => {
    await clear()
    await page.evaluate(() => {
      for (const type of ["keydown", "keyup"]) {
        window.dispatchEvent(new KeyboardEvent(type, {key: "F13", code: "F13", bubbles: true}))
      }
    })
    assert.deepEqual((await state()).calls, [])
  })

  await t.test("a message box out of sight is not dictated into", async () => {
    await page.evaluate(() => {
      document.getElementById("message-dictation").hidden = true
      document.getElementById("message-body").blur()
    })
    await clear()
    await keyboard.down("F13")
    await keyboard.up("F13")
    const now = await state()
    assert.deepEqual(now.calls, [])
    assert.deepEqual(now.seen, ["down:F13", "up:F13"])
    await page.evaluate(() => (document.getElementById("message-dictation").hidden = false))
  })
})

test("on a Mac the keys are named as a Mac names them, and Right Option is suggested", {skip}, async t => {
  const page = await open(t, "", {mac: true})
  const state = () => page.evaluate(() => window.state())
  const keyboard = await keys(page)
  assert.equal((await state()).chosen, "off")
  await page.selectOption("#push-to-talk-key", "AltRight")
  const now = await state()
  assert.ok(now.labels.includes("Right Option (suggested)"))
  assert.ok(now.options.includes("MetaRight"))
  assert.ok(now.labels.includes("Right Command"))
  // A MacBook has no right Control.
  assert.ok(!now.options.includes("ControlRight"))
  assert.match(now.text, /Hold Right Option to dictate/)
  await page.focus("#message-body")
  await page.evaluate(() => window.clear())
  await keyboard.down("AltRight")
  await page.waitForTimeout(HELD)
  await keyboard.up("AltRight")
  assert.deepEqual((await state()).calls, ["down:key", "up:key"])
  assert.deepEqual((await state()).seen, [])
})

const APP = "Mozilla/5.0 (Linux; Android 17; wv) Chrome/140 JosephAndroid/0.3.0"

test("push-to-talk in the Android app", {skip}, async t => {
  // The app adds JosephAndroid/<version> to the browser's name.
  const page = await open(t, "?app", {agent: APP})
  const state = () => page.evaluate(() => window.state())
  const clear = () => page.evaluate(() => window.clear())

  await t.test("the app's own keys are offered, volume down suggested, and the app catches none until one is chosen", async () => {
    const now = await state()
    assert.ok(now.options.includes("VolumeDown"))
    assert.ok(now.options.includes("HeadsetHook"))
    assert.equal(now.chosen, "off")
    assert.ok(now.labels.includes("Volume down (suggested)"))
    assert.deepEqual(
      now.said.filter(m => m.type === "ptt-key"),
      [{type: "ptt-key", key: null}]
    )
  })

  await t.test("a keyboard key chosen in the app tells the app to catch nothing", async () => {
    await clear()
    await page.selectOption("#push-to-talk-key", "F13")
    assert.deepEqual((await state()).said, [{type: "ptt-key", key: null}])
  })

  await t.test("choosing volume down asks the app to catch it", async () => {
    await clear()
    await page.selectOption("#push-to-talk-key", "VolumeDown")
    assert.deepEqual((await state()).said, [{type: "ptt-key", key: "VolumeDown"}])
  })

  await t.test("the app's press and release drive the dictation as a key does", async () => {
    await clear()
    await page.evaluate(() => {
      window.fromApp({type: "ptt", down: true, source: "flic"})
      window.fromApp({type: "ptt", down: false, source: "flic"})
      window.fromApp({type: "ptt", down: true, source: "nonsense"})
      window.fromApp({type: "ptt", down: true})
      window.fromApp({type: "ptt", down: "yes"})
    })
    // A source the page does not know is not acted on.
    assert.deepEqual((await state()).calls, ["down:app-flic", "up:app-flic"])
  })

  await t.test("the app's presses wait while the settings wait for a key", async () => {
    await page.click("#push-to-talk-other")
    await clear()
    await page.evaluate(() => {
      window.fromApp({type: "ptt", down: true, source: "key"})
      window.fromApp({type: "ptt", down: false, source: "key"})
      window.fromApp({type: "ptt", down: true, source: "flic"})
      window.fromApp({type: "ptt", down: false, source: "flic"})
    })
    assert.deepEqual((await state()).calls, [])
    await page.keyboard.press("Escape")
    assert.match((await state()).text, /Hold Volume down/)
  })

  await t.test("a key the app caught after the choice moved off it is not acted on", async () => {
    // The app hears the new choice a moment after the page makes it, and
    // can send a press of the old key in between.
    await page.selectOption("#push-to-talk-key", "F13")
    await clear()
    await page.evaluate(() => {
      window.fromApp({type: "ptt", down: true, source: "key"})
      window.fromApp({type: "ptt", down: false, source: "key"})
    })
    assert.deepEqual((await state()).calls, [])
    await page.selectOption("#push-to-talk-key", "off")
    await clear()
    await page.evaluate(() => {
      window.fromApp({type: "ptt", down: true, source: "key"})
      window.fromApp({type: "ptt", down: true, source: "flic"})
    })
    assert.deepEqual((await state()).calls, [])
    await page.selectOption("#push-to-talk-key", "VolumeDown")
  })

  await t.test("a press of a key the app names counts only while that key is chosen", async () => {
    // Review of #229, finding 8: a press of Volume down that reached the
    // page after Volume up was chosen started a dictation, because the
    // app named only its source.
    await page.selectOption("#push-to-talk-key", "VolumeUp")
    await clear()
    await page.evaluate(() => {
      window.fromApp({type: "ptt", down: true, source: "key", key: "VolumeDown"})
      window.fromApp({type: "ptt", down: false, source: "key"})
    })
    assert.deepEqual((await state()).calls, [])
    await page.evaluate(() => {
      window.fromApp({type: "ptt", down: true, source: "key", key: "VolumeUp"})
      window.fromApp({type: "ptt", down: false, source: "key"})
    })
    assert.deepEqual((await state()).calls, ["down:app-key", "up:app-key"])
    await page.selectOption("#push-to-talk-key", "VolumeDown")
  })

  await t.test("the app's press is not acted on while something is open over the page", async () => {
    await page.evaluate(() => {
      window.layer = {close() {}}
      window.viewers.opened(window.layer)
    })
    await clear()
    await page.evaluate(() => window.fromApp({type: "ptt", down: true, source: "key"}))
    assert.deepEqual((await state()).calls, [])
    await page.evaluate(() => {
      window.fromApp({type: "ptt", down: false, source: "key"})
      window.viewers.closed(window.layer)
    })
  })

  await t.test("the page losing the focus lets go of a key the app caught", async () => {
    // The notification shade can take the focus without the app pausing,
    // and the key's release then goes to the shade.
    await clear()
    await page.evaluate(() => {
      window.fromApp({type: "ptt", down: true, source: "key"})
      window.fromApp({type: "ptt", down: true, source: "flic"})
      window.dispatchEvent(new Event("blur"))
    })
    // A Flic button is heard over Bluetooth, whatever has the focus, so
    // its own release still comes.
    assert.deepEqual((await state()).calls, ["down:app-key", "down:app-flic", "up:app-key"])
    await page.evaluate(() => window.fromApp({type: "ptt", down: false, source: "flic"}))
    assert.deepEqual((await state()).calls, ["down:app-key", "down:app-flic", "up:app-key", "up:app-flic"])
  })

  await t.test("with no message box left the app is told to catch nothing", async () => {
    await clear()
    await page.evaluate(() => window.unmount())
    assert.deepEqual((await state()).said, [{type: "ptt-key", key: null}])
    await clear()
    await page.evaluate(() => window.mount())
    assert.deepEqual((await state()).said, [{type: "ptt-key", key: "VolumeDown"}])
  })
})

test("an app too old to catch keys is offered none of them", {skip}, async t => {
  // Versions before 0.3.0 have the same name, but no push-to-talk.
  const page = await open(t, "?app", {
    agent: "Mozilla/5.0 (Linux; Android 17; wv) Chrome/140 JosephAndroid/0.2.0",
    init: () => localStorage.setItem("joseph:ptt-key", "VolumeDown"),
  })
  const now = await page.evaluate(() => window.state())
  assert.ok(!now.options.includes("VolumeDown"))
  assert.ok(!now.options.includes("HeadsetHook"))
  // A volume key chosen before is not in use, and the settings say so.
  assert.equal(now.chosen, "off")
  assert.match(now.text, /off/)
})

test("off wins on the page even when it cannot be stored", {skip}, async t => {
  // Local storage can be full, or refuse writes in a private window.
  const page = await open(t, "", {
    init: () => {
      const setItem = Storage.prototype.setItem
      if (!sessionStorage.getItem("seeded")) {
        setItem.call(sessionStorage, "seeded", "1")
        setItem.call(localStorage, "joseph:ptt-key", "F13")
      }
      Storage.prototype.setItem = () => {
        throw new DOMException("full", "QuotaExceededError")
      }
    },
  })
  const keyboard = await keys(page)
  assert.equal((await page.evaluate(() => window.state())).chosen, "F13")
  await page.selectOption("#push-to-talk-key", "off")
  await page.focus("#message-body")
  await page.evaluate(() => window.clear())
  await keyboard.down("F13")
  await keyboard.up("F13")
  const now = await page.evaluate(() => window.state())
  assert.deepEqual(now.calls, [])
  assert.deepEqual(now.seen, ["down:F13", "up:F13"])
  assert.equal(now.chosen, "off")
  assert.match(now.text, /off/)

  // Review of #229, finding 7: after a reload the key stored before came
  // back.
  await page.reload()
  await page.waitForFunction(() => window.ready)
  assert.equal((await page.evaluate(() => window.state())).chosen, "off")
  await page.focus("#message-body")
  await keyboard.down("F13")
  await keyboard.up("F13")
  assert.deepEqual((await page.evaluate(() => window.state())).calls, [])
})

test("an app with no bridge to the page is offered none of its keys", {skip}, async t => {
  // The app gives the page window.JosephAndroid only where its WebView
  // supports WEB_MESSAGE_LISTENER. Without it the app cannot be told
  // which key to catch, whatever its version.
  const page = await open(t, "", {agent: APP, init: () => localStorage.setItem("joseph:ptt-key", "VolumeDown")})
  const now = await page.evaluate(() => window.state())
  assert.ok(!now.options.includes("VolumeDown"))
  assert.equal(now.chosen, "off")
})

test("Shift+Enter while Right Control is held for push-to-talk is a new line, not a send", {skip}, async t => {
  const page = await open(t, "?composer", {key: "ControlRight"})
  const state = () => page.evaluate(() => window.state())
  const keyboard = await keys(page)
  await page.focus("#message-body")
  await page.keyboard.type("hello")
  await page.evaluate(() => window.clear())
  await keyboard.down("ControlRight")
  await page.waitForTimeout(HELD)
  // Enter carries ctrlKey while Right Control is down.
  await keyboard.down("Enter", false, CTRL | SHIFT)
  await keyboard.up("Enter", CTRL | SHIFT)
  await keyboard.up("ControlRight")
  let now = await state()
  assert.deepEqual(now.calls, ["down:key", "up:key"])
  assert.ok(!now.seen.includes("submit"), JSON.stringify(now.seen))
  assert.equal(now.box, "hello\n")

  // Right Control pressed with Enter at once is Ctrl+Enter, and sends.
  await page.evaluate(() => window.clear())
  await keyboard.down("ControlRight")
  await keyboard.down("Enter", false, CTRL)
  await keyboard.up("Enter", CTRL)
  await keyboard.up("ControlRight")
  now = await state()
  assert.deepEqual(now.calls, [])
  assert.ok(now.seen.includes("submit"), JSON.stringify(now.seen))
})
