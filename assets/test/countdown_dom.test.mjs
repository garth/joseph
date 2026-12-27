// The countdown before the assistant gesture's words are sent (assist.js),
// in a real browser with the app's own style sheet, the `Underlay` hook on
// the lower stack and `ScrollBottom` on the list. The box floats over the
// end of the conversation as the "Working" line does, so the list makes
// room for it; a bar says how long is left and goes by the same clock as
// the send. What stops the countdown is tested in read_aloud_dom.test.mjs.
//
// It needs playwright-core and a Chromium, as busy_line_dom.test.mjs
// does, and is skipped without them. DOM_TEST_BROWSER=webkit runs it in
// Playwright's WebKit.
import {test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {homedir} from "node:os"
import {join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"

const root = fileURLToPath(new URL("../..", import.meta.url))
const assets = join(root, "assets")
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

const engine = process.env.DOM_TEST_BROWSER === "webkit" ? "webkit" : "chromium"
const chrome = chromiumPath()
const skip = !existsSync(driver)
  ? "playwright-core is not installed in dev/screenshots"
  : engine === "chromium" && !chrome
    ? "no Chromium found; set CHROMIUM_PATH"
    : false

const ORIGIN = "http://joseph.test"

// The box is 120 pixels tall, the line 24, and the stack's gap is 8.
const GAP = 8
const BOX = 120
const LINE = 24

const PAGE = `<!doctype html>
<html><head><link rel="stylesheet" href="/css/app.css"><style>
  *, ::before, ::after { box-sizing: border-box; }
  body { margin: 0; }
  #conversation { height: 500px; width: 360px; }
  #messages > * { height: 80px; }
  #messages > :not(:last-child) { margin-bottom: 14px; }
  [data-motion-skip] { display: none; }
  #messages-jump { height: 0; }
  #coordinator-busy { height: ${LINE}px; }
  #message-assist { height: ${BOX}px; right: 0; left: 0; }
  #message-assist button { height: 44px; }
  [data-assist-bar] { display: block; height: 4px; width: 56px; }
  [data-assist-bar] > * { display: block; height: 100%; width: 0%; }
  #message-form { height: 60px; }
</style></head><body>
<section id="conversation" class="under">
  <div id="messages" class="under-scroll" data-motion="on" data-jump="messages-jump" data-filter="all">
    <div id="messages-empty" data-motion-skip>Nothing yet.</div>
  </div>
  <div id="conversation-bottom" class="under-bottom" data-underlay="--under-bottom">
    <div id="messages-jump" class="h-0" data-underlay-lift><button data-label="Go to the latest message"><span data-count hidden></span></button></div>
    <div id="coordinator-busy" class="under-float" data-underlay-float data-shown="false">Working</div>
    <div id="message-assist" class="under-float" phx-update="ignore" data-underlay-float="wide" data-shown="false" inert>
      <p data-assist-words></p>
      <button type="button" data-assist-cancel>Don't send</button>
      <button type="button" data-assist-send>Send now</button>
      <span data-assist-bar><span></span></span>
    </div>
    <form id="message-form"><textarea id="message-body"></textarea></form>
  </div>
</section>
<span id="message-dictation" data-assist="message-assist"></span>
<script type="module">
  import {ScrollBottom} from "/js/hooks.js"
  import {Underlay} from "/js/underlay.js"
  import {assistFinished, assistMounted} from "/js/assist.js"
  const list = document.getElementById("messages")
  const line = document.getElementById("coordinator-busy")
  const panel = document.getElementById("message-assist")
  const bar = panel.querySelector("[data-assist-bar] > *")
  const box = document.getElementById("message-body")

  window.said = []
  // Connected to the server, unless the test says not.
  window.liveSocket = {isConnected: () => !window.offline}
  window.sentAt = null
  const hook = {
    el: document.getElementById("message-dictation"),
    state: "idle",
    box: () => box,
    say: text => said.push(text),
    hint: () => {},
    write() {},
  }
  window.hook = hook
  document.getElementById("message-form").addEventListener("submit", event => {
    event.preventDefault()
    window.sentAt = performance.now()
    window.barAtSend = bar.getAnimations()[0]?.currentTime ?? null
    window.shownAtSend = panel.dataset.shown
  })

  window.add = text => {
    const el = document.createElement("div")
    el.id = "m" + list.children.length
    el.setAttribute("data-phx-stream", "0")
    el.textContent = text
    list.appendChild(el)
  }
  window.load = busy => {
    for (let i = 0; i < 10; i++) window.add("message " + i)
    line.dataset.shown = String(busy)
    Object.assign(Object.create(ScrollBottom), {el: list}).mounted()
    Object.assign(Object.create(Underlay), {el: document.getElementById("conversation-bottom")}).mounted()
    assistMounted(hook)
  }
  // The gesture's words are in the box and the phone is unlocked: a page
  // outside the app goes straight to the countdown.
  window.count = () => {
    box.value = "Book a table"
    window.countedAt = performance.now()
    assistFinished(hook, {text: "Book a table", wasEmpty: true})
  }
  window.bar = () => bar.getAnimations().map(run => ({at: run.currentTime, lasts: run.effect.getTiming().duration, state: run.playState}))
  window.frame = () => new Promise(resolve => requestAnimationFrame(resolve))
  window.slides = () =>
    document.getAnimations().filter(run => run.transitionProperty && run.playState === "running").map(run => [run.transitionProperty, run.effect.target.id])
  // Ends what slides, once the hooks have answered in their microtasks,
  // and gives the list the frames of its last step.
  window.finish = async () => {
    for (let i = 0; i < 10; i++) await null
    for (const run of document.getAnimations()) if (run.transitionProperty) run.finish()
    await window.frame()
    await window.frame()
  }
  window.look = () => {
    const at = el => {
      const {top, bottom} = el.getBoundingClientRect()
      return {top: Math.round(top), bottom: Math.round(bottom)}
    }
    return {
      panel: at(panel),
      line: at(line),
      form: at(document.getElementById("message-form")),
      jump: at(document.getElementById("messages-jump")),
      last: at(list.lastElementChild),
      shown: panel.dataset.shown,
      inert: panel.inert,
      visible: getComputedStyle(panel).visibility,
      gap: list.scrollHeight - list.scrollTop - list.clientHeight,
      top: list.scrollTop,
      padding: parseFloat(getComputedStyle(list).paddingBottom),
      way: list.dataset.floatWay ?? null,
    }
  }
  window.ready = true
</script>
</body></html>`

async function open(t, {busy = false, reduced = false} = {}) {
  const {chromium, webkit} = await import(pathToFileURL(driver).href)
  const browser = engine === "webkit" ? await webkit.launch() : await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const page = await browser.newPage()
  page.setDefaultTimeout(8_000)
  await page.emulateMedia({reducedMotion: reduced ? "reduce" : "no-preference"})
  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    const file = [join(assets, pathname), join(assets, pathname + ".js")].find(path => /\.(js|css)$/.test(path) && existsSync(path))
    if (!file) return route.fulfill({status: 404, body: ""})
    return route.fulfill({contentType: file.endsWith(".css") ? "text/css" : "text/javascript", body: readFileSync(file, "utf8")})
  })
  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.ready === true)
  await page.evaluate(busy => window.load(busy), busy)
  await page.waitForFunction(() => !document.querySelector("[data-underlay-settling]"))
  await page.evaluate(() => window.finish())
  return page
}

const look = page => page.evaluate(() => window.look())
const count = page => page.evaluate(async () => (window.count(), await window.finish(), window.look()))

test("the conversation makes room for the countdown and stays at its end", {skip}, async t => {
  const page = await open(t)
  const before = await look(page)
  assert.equal(before.visible, "hidden")
  const now = await count(page)
  assert.equal(now.visible, "visible")
  assert.equal(now.inert, false)
  // On the message box, and clear of the last message.
  assert.equal(now.panel.bottom, now.form.top - GAP)
  assert.ok(now.last.bottom <= now.panel.top - GAP, JSON.stringify(now))
  assert.equal(now.padding, before.padding + BOX + GAP)
  assert.equal(now.gap, 0)

  await t.test("and takes the room back when it is stopped", async () => {
    await page.click("[data-assist-cancel]")
    assert.equal((await look(page)).way, "out")
    await page.evaluate(() => window.finish())
    const after = await look(page)
    assert.equal(after.visible, "hidden")
    assert.equal(after.inert, true)
    assert.equal(after.padding, before.padding)
    assert.equal(after.gap, 0)
    assert.equal(await page.evaluate(() => window.sentAt), null)
  })
})

test("it comes and goes as the Working line does", {skip}, async t => {
  const page = await open(t)
  const slides = () => page.evaluate(async () => {
    for (let i = 0; i < 10; i++) await null
    return window.slides().map(slide => slide.join(" ")).sort()
  })
  await page.evaluate(() => window.count())
  const coming = await slides()
  for (const what of ["opacity message-assist", "scale message-assist", "translate message-assist", "--under-float-room messages"])
    assert.ok(coming.includes(what), `no ${what} in ${coming}`)
  await page.evaluate(() => window.finish())
  await page.evaluate(() => document.querySelector("[data-assist-cancel]").click())
  const going = await slides()
  for (const what of ["opacity message-assist", "--under-float-room messages"])
    assert.ok(going.includes(what), `no ${what} in ${going}`)
})

test("with the Working line it stays on the message box, and the line stands above it", {skip}, async t => {
  const page = await open(t, {busy: true})
  const before = await look(page)
  assert.equal(before.line.bottom, before.form.top - GAP)
  const now = await count(page)
  assert.equal(now.panel.bottom, now.form.top - GAP)
  assert.equal(now.line.bottom, now.panel.top - GAP)
  assert.ok(now.last.bottom <= now.line.top - GAP, JSON.stringify(now))
  assert.equal(now.gap, 0)
  // The button that goes to the latest message is off it as well.
  assert.equal(before.jump.top - now.jump.top, BOX + GAP)

  await t.test("which can go and come back without moving it", async () => {
    for (const shown of ["false", "true"]) {
      await page.evaluate(async shown => {
        document.getElementById("coordinator-busy").dataset.shown = shown
        await window.finish()
      }, shown)
      assert.deepEqual((await look(page)).panel, now.panel)
    }
  })
  await page.click("[data-assist-cancel]")
  await page.evaluate(() => window.finish())
  assert.deepEqual((await look(page)).line, before.line)
})

test("a reader scrolled back sees it, and is left where they are", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(async () => {
    document.getElementById("messages").scrollTop = 100
    await window.frame()
    await window.frame()
  })
  const now = await count(page)
  assert.equal(now.top, 100)
  assert.equal(now.visible, "visible")
  assert.equal(now.panel.bottom, now.form.top - GAP)
})

test("the bar fills with the clock that sends", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => window.count())
  await page.evaluate(() => window.frame())
  // The first frame draws the box; the clock starts with the second.
  await page.evaluate(() => window.frame())
  const [bar] = await page.evaluate(() => window.bar())
  assert.equal(bar.lasts, 3_000)
  assert.equal(bar.state, "running")
  // From the left, as a file's upload does.
  const full = () => page.evaluate(() => {
    const bar = document.querySelector("[data-assist-bar] > *")
    const [fill, track] = [bar, bar.parentElement].map(el => el.getBoundingClientRect())
    return {left: fill.left - track.left, share: fill.width / track.width}
  })
  const early = await full()
  await page.waitForTimeout(500)
  const later = await full()
  assert.equal(later.left, 0)
  assert.ok(early.share < 0.5 && later.share > early.share, JSON.stringify({early, later}))
  await page.waitForFunction(() => window.sentAt !== null)
  const {took, at, shown} = await page.evaluate(() => ({took: window.sentAt - window.countedAt, at: window.barAtSend, shown: window.shownAtSend}))
  assert.ok(took >= 3_000, `sent after ${took} ms`)
  // The bar was full, or all but.
  assert.ok(at >= 2_900, `the bar was at ${at} ms`)
  assert.equal(shown, "true")
  // Told once, with how to stop it.
  assert.deepEqual(await page.evaluate(() => window.said), ["This will be sent in 3 seconds. Press Don't send to stop it."])
})

test("a page slow to draw gives the whole time from the frame after its first", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => {
    const frame = window.requestAnimationFrame.bind(window)
    window.requestAnimationFrame = fun => setTimeout(() => frame(fun), 1_000)
    window.count()
  })
  await page.waitForTimeout(500)
  assert.deepEqual(await page.evaluate(() => window.bar()), [], "the bar ran before it was drawn")
  await page.waitForFunction(() => window.sentAt !== null)
  const took = await page.evaluate(() => window.sentAt - window.countedAt)
  assert.ok(took >= 5_000, `sent after ${took} ms`)
  assert.ok((await page.evaluate(() => window.barAtSend)) >= 2_900)
})

test("the clock waits for the frame after the one that draws the box", {skip}, async t => {
  const page = await open(t)
  const bars = await page.evaluate(() => {
    const frames = []
    window.requestAnimationFrame = fun => frames.push(fun)
    window.count()
    const now = () => window.bar().length
    const before = now()
    frames.shift()(performance.now())
    const drawn = now()
    frames.shift()(performance.now())
    return {before, drawn, after: now()}
  })
  assert.deepEqual(bars, {before: 0, drawn: 0, after: 1})
})

test("a page that draws only once sends nothing, and nor does a countdown stopped between its frames", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => {
    window.frames_ = []
    window.requestAnimationFrame = fun => frames_.push(fun)
    window.cancelAnimationFrame = id => (frames_[id - 1] = null)
    window.count()
    frames_[0](performance.now())
  })
  await page.waitForFunction(() => window.look().shown === "false")
  assert.equal(await page.evaluate(() => window.sentAt), null)
  // The second frame was called off with the countdown.
  assert.equal(await page.evaluate(() => frames_[1]), null)
})

test("with no box to show the words in, they are kept", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => {
    document.getElementById("message-assist").remove()
    window.count()
  })
  await page.waitForTimeout(100)
  assert.equal(await page.evaluate(() => window.sentAt), null)
  assert.equal(await page.evaluate(() => document.getElementById("message-body").value), "Book a table")
  assert.ok((await page.evaluate(() => window.said)).includes("Not sent"))
})

test("a page that draws nothing sends nothing", {skip}, async t => {
  const page = await open(t)
  await page.evaluate(() => {
    window.requestAnimationFrame = () => 0
    window.count()
  })
  await page.waitForFunction(() => window.look().shown === "false")
  assert.equal(await page.evaluate(() => window.sentAt), null)
  assert.equal(await page.evaluate(() => document.getElementById("message-body").value), "Book a table")
})

test("once sent it gives way to the message", {skip}, async t => {
  const page = await open(t)
  await count(page)
  await page.click("[data-assist-send]")
  let now = await look(page)
  // Still there, with nothing to press, and the bar at rest.
  assert.equal(now.shown, "true")
  assert.equal(now.inert, true)
  assert.deepEqual((await page.evaluate(() => window.bar())).map(bar => bar.state), ["paused"])
  await page.evaluate(() => window.add("Book a table"))
  await page.waitForFunction(() => window.look().shown === "false")
  // The room goes back with the timing of the message growing in, so that
  // the end of the list moves one way.
  assert.equal((await look(page)).way, "in")
  await page.evaluate(() => window.finish())
  now = await look(page)
  assert.equal(now.visible, "hidden")
  assert.ok(now.gap <= 1, JSON.stringify(now))

  await t.test("and goes by itself when none comes", async () => {
    await count(page)
    // The bar starts again for the next words.
    assert.equal((await page.evaluate(() => window.bar())).length, 1)
    await page.click("[data-assist-send]")
    assert.equal((await look(page)).shown, "true")
    await page.waitForFunction(() => window.look().shown === "false", null, {timeout: 3_000})
    assert.equal((await look(page)).way, "out")
  })
})

test("with reduced motion nothing slides and the bar still runs", {skip}, async t => {
  const page = await open(t, {reduced: true})
  const slides = await page.evaluate(async () => {
    window.count()
    for (let i = 0; i < 10; i++) await null
    return window.slides()
  })
  assert.deepEqual(slides, [])
  await page.evaluate(() => window.frame())
  await page.evaluate(() => window.frame())
  assert.equal((await page.evaluate(() => window.bar()))[0].state, "running")
  await page.evaluate(() => window.finish())
  assert.equal((await look(page)).gap, 0)
})
