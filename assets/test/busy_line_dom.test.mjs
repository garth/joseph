// The "Working" line in a real browser: it fades in and out over the end
// of the conversation, and the room the list keeps for it slides with it
// (`--under-float-room` in app.css), so the messages slide up to make
// room and back down after it. The page has the app's own style sheet,
// read as it is (the browser passes over Tailwind's own at-rules), the
// `Underlay` hook on the lower stack and `ScrollBottom` on the list, and
// stands in for LiveView by changing the line's `data-shown`.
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

const chrome = chromiumPath()
const skip = !existsSync(driver)
  ? "playwright-core is not installed in dev/screenshots"
  : !chrome
    ? "no Chromium found; set CHROMIUM_PATH"
    : false

const ORIGIN = "http://joseph.test"

// The line is 24 pixels tall and the stack's gap is 8 (0.5rem), so the
// list keeps 32 pixels more while it shows.
const ROOM = 32

const PAGE = `<!doctype html>
<html><head><link rel="stylesheet" href="/css/app.css"><style>
  /* Tailwind's preflight, which the page does not have. */
  *, ::before, ::after { box-sizing: border-box; }
  body { margin: 0; }
  #conversation { height: 400px; width: 360px; }
  #messages > * { height: 80px; }
  #messages > :not(:last-child) { margin-bottom: 14px; }
  [data-motion-skip] { display: none; }
  #messages-jump { height: 0; }
  #coordinator-busy { height: 24px; box-sizing: border-box; }
  #box { height: 60px; }
</style></head><body>
<section id="conversation" class="under">
  <div id="messages" class="under-scroll" data-motion="on" data-jump="messages-jump" data-filter="all">
    <div id="messages-empty" data-motion-skip>Nothing yet.</div>
  </div>
  <div id="conversation-bottom" class="under-bottom" data-underlay="--conversation-bottom">
    <div id="messages-jump" class="h-0"><button data-label="Go to the latest message"><span data-count hidden></span></button></div>
    <div id="coordinator-busy" class="under-float" data-underlay-float data-shown="false">Working</div>
    <div id="box">Message Joseph</div>
  </div>
</section>
<script type="module">
  import {ScrollBottom} from "/js/hooks.js"
  import {Underlay} from "/js/underlay.js"
  const list = document.getElementById("messages")
  const line = document.getElementById("coordinator-busy")

  // As LiveView mounts them, in the order of the page.
  window.load = (count, shown) => {
    for (let i = 0; i < count; i++) {
      const el = document.createElement("div")
      el.id = "m" + i
      el.setAttribute("data-phx-stream", "0")
      el.textContent = "message " + i
      list.appendChild(el)
    }
    line.dataset.shown = String(shown)
    window.scroll = Object.assign(Object.create(ScrollBottom), {el: list})
    window.scroll.mounted()
    window.underlay = Object.assign(Object.create(Underlay), {el: document.getElementById("conversation-bottom")})
    window.underlay.mounted()
  }
  window.show = shown => (line.dataset.shown = String(shown))
  window.moving = () =>
    document
      .getAnimations()
      .filter(run => run.playState === "running" || run.pending)
      .map(run => [run.transitionProperty || run.id, run.effect.target.id])
  window.gap = () => list.scrollHeight - list.scrollTop - list.clientHeight
  window.padding = () => parseFloat(getComputedStyle(list).paddingBottom)
  window.frames = ms =>
    new Promise(resolve => {
      const seen = []
      const start = performance.now()
      const frame = () => {
        seen.push({top: list.scrollTop, gap: window.gap(), padding: window.padding(), opacity: Number(getComputedStyle(line).opacity)})
        if (performance.now() - start < ms) requestAnimationFrame(frame)
        else resolve(seen)
      }
      requestAnimationFrame(frame)
    })
  window.ready = true
</script>
</body></html>`

const steady = (values, direction) =>
  values.every((value, i) => i === 0 || direction * (value - values[i - 1]) >= 0)

test("the Working line in a browser", {skip}, async t => {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const page = await browser.newPage()
  page.setDefaultTimeout(5_000)

  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    // The app's own style sheet, as it stands. Tailwind's imports are not
    // served, so only the app's own rules apply.
    if (pathname.startsWith("/css/")) {
      const file = join(assets, pathname)
      if (existsSync(file)) return route.fulfill({contentType: "text/css", body: readFileSync(file, "utf8")})
    }
    if (pathname.startsWith("/js/")) {
      // The app's modules import one another with and without `.js`.
      const file = [join(assets, pathname), join(assets, pathname + ".js")].find(existsSync)
      if (file) return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })

  const fresh = async ({count = 8, shown = false, reduced = false} = {}) => {
    await page.emulateMedia({reducedMotion: reduced ? "reduce" : "no-preference"})
    await page.goto(`${ORIGIN}/`)
    await page.waitForFunction(() => window.ready === true)
    await page.evaluate(([count, shown]) => window.load(count, shown), [count, shown])
    // The first measure's two frames of stillness, and then some.
    await page.waitForTimeout(100)
  }
  const show = shown => page.evaluate(shown => window.show(shown), shown)
  const moving = () => page.evaluate(() => window.moving())
  const gap = () => page.evaluate(() => window.gap())
  const padding = () => page.evaluate(() => window.padding())
  const top = () => page.evaluate(() => document.getElementById("messages").scrollTop)
  const watch = ms => page.evaluate(ms => window.frames(ms), ms)
  const settle = () => page.waitForTimeout(400)

  await t.test("a page that opens while Joseph works slides nothing and starts at the end", async () => {
    await fresh({shown: false})
    const idle = await padding()
    await fresh({shown: true})
    assert.deepEqual(await moving(), [])
    assert.equal(await gap(), 0)
    assert.equal(await padding(), idle + ROOM)
  })

  await t.test("the line fades in and the messages slide up to make room, staying at the end", async () => {
    await fresh()
    const before = await top()
    const idle = await padding()
    await show(true)
    const running = (await moving()).map(([what, id]) => `${id}:${what}`).sort()
    assert.ok(running.includes("messages:--under-float-room"), `the room did not slide: ${running}`)
    assert.ok(running.includes("coordinator-busy:opacity"), `the line did not fade in: ${running}`)
    const frames = await watch(450)
    const tops = frames.map(frame => frame.top)
    assert.ok(tops[0] - before < 16, `the list jumped from ${before} to ${tops[0]}`)
    assert.ok(steady(tops, 1), `the list did not slide up steadily: ${tops}`)
    assert.ok(new Set(tops).size >= 4, `the list moved in too few steps: ${JSON.stringify(frames)}`)
    assert.ok(frames.every(frame => frame.gap <= 1), `the list left its end: ${JSON.stringify(frames)}`)
    assert.ok(steady(frames.map(frame => frame.opacity), 1), "the line did not fade in steadily")
    assert.equal(await gap(), 0)
    assert.equal(await padding(), idle + ROOM)
    assert.equal(await top(), before + ROOM)
  })

  await t.test("the line fades out and the messages slide back down, staying at the end", async () => {
    await fresh({shown: true})
    const before = await top()
    const busy = await padding()
    await show(false)
    const frames = await watch(450)
    const tops = frames.map(frame => frame.top)
    assert.ok(before - tops[0] < 16, `the list jumped from ${before} to ${tops[0]}`)
    assert.ok(steady(tops, -1), `the list did not slide down steadily: ${tops}`)
    assert.ok(new Set(tops).size >= 4, `the list moved in too few steps: ${JSON.stringify(frames)}`)
    assert.ok(frames.every(frame => frame.gap <= 1), `the list left its end: ${JSON.stringify(frames)}`)
    // Visible while it fades, and hidden once it has gone.
    assert.ok(frames[1].opacity > 0, "the line vanished at once")
    assert.equal(await page.evaluate(() => getComputedStyle(document.getElementById("coordinator-busy")).visibility), "hidden")
    assert.equal(await gap(), 0)
    assert.equal(await padding(), busy - ROOM)
    assert.equal(await top(), before - ROOM)
  })

  await t.test("a reader scrolled back is left where they are", async () => {
    await fresh()
    await page.evaluate(() => (document.getElementById("messages").scrollTop = 100))
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))))
    await show(true)
    await settle()
    assert.equal(await top(), 100)
    await show(false)
    await settle()
    assert.equal(await top(), 100)
  })

  await t.test("a flicker of busy and idle stacks nothing and ends at the end", async () => {
    await fresh()
    const idle = await padding()
    const counts = await page.evaluate(async () => {
      const seen = []
      for (const shown of [true, false, true, false, true]) {
        window.show(shown)
        await new Promise(r => setTimeout(r, 30))
        seen.push(window.moving().length)
      }
      return seen
    })
    // At most the room's slide and the line's four properties (opacity,
    // translate, scale and, on the way out, visibility) at once: a
    // transition turned back replaces the one before.
    assert.ok(counts.every(count => count <= 5), `animations stacked: ${counts}`)
    await settle()
    assert.deepEqual(await moving(), [])
    assert.equal(await gap(), 0)
    assert.equal(await padding(), idle + ROOM)
  })

  await t.test("with reduced motion the line and the room change at once", async () => {
    await fresh({reduced: true})
    const idle = await padding()
    await show(true)
    assert.deepEqual(await moving(), [])
    await page.evaluate(() => new Promise(r => requestAnimationFrame(r)))
    assert.equal(await padding(), idle + ROOM)
    assert.equal(await gap(), 0)
    await show(false)
    assert.deepEqual(await moving(), [])
    await page.evaluate(() => new Promise(r => requestAnimationFrame(r)))
    assert.equal(await padding(), idle)
    assert.equal(await gap(), 0)
  })
})
