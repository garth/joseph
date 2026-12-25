// The "Working" line in a real browser: it fades in and out over the end
// of the conversation, and the room the list keeps for it slides with it
// (`--under-float-room` in app.css), so the messages slide up to make
// room and back down after it. The page has the app's own style sheet,
// read as it is (the browser passes over Tailwind's own at-rules), the
// `Underlay` hook on the lower stack and `ScrollBottom` on the list, and
// stands in for LiveView by changing the line's `data-shown` and, as the
// server does beside it, the list's `data-float-shown`.
//
// Nothing here goes by the clock, since a busy machine may draw a frame
// only every few hundred milliseconds: the slides are held still and put
// at each moment of their time by hand (`play`), with a frame drawn at
// each, and are ended by hand (`finish`).
//
// It needs playwright-core in dev/screenshots/node_modules (run.sh there
// installs it, or `npm install --prefix dev/screenshots`) and a Chromium:
// CHROMIUM_PATH, or the newest in ~/.cache/ms-playwright. Without either
// it is skipped, saying why. DOM_TEST_BROWSER=webkit runs it in
// Playwright's WebKit, the engine of every browser on an iPhone.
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
  <div id="conversation-bottom" class="under-bottom" data-underlay="--under-bottom">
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
    window.show(shown)
    window.scroll = Object.assign(Object.create(ScrollBottom), {el: list})
    window.scroll.mounted()
    window.underlay = Object.assign(Object.create(Underlay), {el: document.getElementById("conversation-bottom")})
    window.underlay.mounted()
  }
  window.show = shown => {
    line.dataset.shown = String(shown)
    list.dataset.floatShown = String(shown)
  }
  window.moving = () =>
    document
      .getAnimations()
      .filter(run => run.playState === "running" || run.pending)
      .map(run => [run.transitionProperty || run.id, run.effect.target.id])
  // Every transition that has begun since the page was made.
  window.begun = []
  document.addEventListener("transitionrun", event => window.begun.push([event.propertyName, event.target.id]))
  window.frame = () => new Promise(resolve => requestAnimationFrame(resolve))
  // Changes the line and lets the hooks, which answer in microtasks, write
  // the room. No frame is drawn before this is done.
  window.change = async shown => {
    window.show(shown)
    for (let i = 0; i < 10; i++) await null
  }
  // Holds what is moving where it is. At a rate of 0 it still counts as
  // running, which it must for the list to follow it, and a pause would not.
  window.hold = () => {
    const runs = document.getAnimations()
    for (const run of runs) run.playbackRate = 0
    return runs
  }
  // Changes the line, puts what then moves at \`steps\` moments from its
  // start to just before its end, and says what the page showed at each.
  // The time is moved between two frames and the page read inside the next
  // one, after the list's own step and before the layout: a list that does
  // not follow its end is then still short of it, though its size observer
  // would put it right before the frame is painted.
  window.play = async (shown, steps) => {
    await window.change(shown)
    const running = window.moving()
    const runs = window.hold()
    const end = Math.max(...runs.map(run => run.effect.getComputedTiming().endTime))
    const seen = []
    for (let i = 0; i < steps; i++) {
      await new Promise(resolve => setTimeout(resolve))
      for (const run of runs) run.currentTime = (end * i) / steps
      await window.frame()
      const {opacity, visibility} = getComputedStyle(line)
      seen.push({top: list.scrollTop, gap: window.gap(), padding: window.padding(), opacity: Number(opacity), visibility})
    }
    await window.finish()
    return {running, seen}
  }
  // Ends what is moving, and gives the list the frames of its last step.
  window.finish = async () => {
    for (const run of document.getAnimations()) {
      run.playbackRate = 1
      run.finish()
    }
    await window.frame()
    await window.frame()
  }
  window.gap = () => list.scrollHeight - list.scrollTop - list.clientHeight
  window.padding = () => parseFloat(getComputedStyle(list).paddingBottom)
  window.ready = true
</script>
</body></html>`

const steady = (values, direction) =>
  values.every((value, i) => i === 0 || direction * (value - values[i - 1]) >= 0)

test("the Working line in a browser", {skip}, async t => {
  const {chromium, webkit} = await import(pathToFileURL(driver).href)
  const browser = engine === "webkit" ? await webkit.launch() : await chromium.launch({executablePath: chrome})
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
    // The first measure's two frames of stillness, and one more.
    await page.waitForFunction(() => !document.querySelector("[data-underlay-settling]"))
    await page.evaluate(() => window.frame())
  }
  const show = shown => page.evaluate(shown => window.change(shown), shown)
  const play = shown => page.evaluate(shown => window.play(shown, 12), shown)
  const finish = () => page.evaluate(() => window.finish())
  const moving = () => page.evaluate(() => window.moving())
  const gap = () => page.evaluate(() => window.gap())
  const padding = () => page.evaluate(() => window.padding())
  const top = () => page.evaluate(() => document.getElementById("messages").scrollTop)

  await t.test("a page that opens while Joseph works slides nothing and starts at the end", async () => {
    await fresh({shown: false})
    const idle = await padding()
    await fresh({shown: true})
    // Not even one that is over by now. The line's own fade is left out:
    // `load` shows it on a page already drawn, which no server does.
    const slid = await page.evaluate(() => window.begun.filter(([, id]) => id === "messages"))
    assert.deepEqual(slid, [])
    assert.deepEqual(await moving(), [])
    assert.equal(await gap(), 0)
    assert.equal(await padding(), idle + ROOM)
  })

  await t.test("the line fades in and the messages slide up to make room, staying at the end", async () => {
    await fresh()
    const before = await top()
    const idle = await padding()
    const {running: found, seen: frames} = await play(true)
    const running = found.map(([what, id]) => `${id}:${what}`).sort()
    assert.ok(running.includes("messages:--under-float-room"), `the room did not slide: ${running}`)
    assert.ok(running.includes("coordinator-busy:opacity"), `the line did not fade in: ${running}`)
    const tops = frames.map(frame => frame.top)
    assert.equal(tops[0], before, "the list jumped")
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
    const {seen: frames} = await play(false)
    const tops = frames.map(frame => frame.top)
    assert.equal(tops[0], before, "the list jumped")
    assert.ok(steady(tops, -1), `the list did not slide down steadily: ${tops}`)
    assert.ok(new Set(tops).size >= 4, `the list moved in too few steps: ${JSON.stringify(frames)}`)
    assert.ok(frames.every(frame => frame.gap <= 1), `the list left its end: ${JSON.stringify(frames)}`)
    // Visible while it fades, and hidden once it has gone.
    assert.ok(frames.every(frame => frame.opacity > 0 && frame.visibility === "visible"), `the line vanished: ${JSON.stringify(frames)}`)
    assert.ok(steady(frames.map(frame => frame.opacity), -1), "the line did not fade out steadily")
    assert.equal(await page.evaluate(() => getComputedStyle(document.getElementById("coordinator-busy")).visibility), "hidden")
    assert.equal(await gap(), 0)
    assert.equal(await padding(), busy - ROOM)
    assert.equal(await top(), before - ROOM)
  })

  await t.test("the room slides with the messages' timings, in for the way in and out for the way out", async () => {
    const timing = () =>
      page.evaluate(() => {
        const style = getComputedStyle(document.getElementById("messages"))
        return [style.transitionProperty, style.transitionDuration, style.transitionTimingFunction]
      })
    // The change and the look at what it set going are one step, so that
    // it cannot be over before it is looked at.
    const slides = shown =>
      page.evaluate(async shown => {
        await window.change(shown)
        return document
          .getAnimations()
          .filter(run => run.transitionProperty === "--under-float-room")
          .map(run => run.effect.getTiming().duration)
      }, shown)
    await fresh({shown: true})
    assert.deepEqual(await timing(), ["--under-float-room", "0.24s", "cubic-bezier(0.2, 0, 0, 1)"])
    const running = await slides(false)
    assert.deepEqual(await timing(), ["--under-float-room", "0.22s", "cubic-bezier(0.4, 0, 0.2, 1)"])
    assert.deepEqual(running, [220])
    await finish()
    assert.deepEqual(await slides(true), [240])
  })

  await t.test("the sizes are written on the list and the stack, and nothing on the page above them", async () => {
    await fresh({shown: true})
    const found = await page.evaluate(() => {
      const names = el => Array.from(el.style).sort()
      return {
        root: names(document.documentElement),
        box: names(document.getElementById("conversation")),
        list: names(document.getElementById("messages")),
        stack: names(document.getElementById("conversation-bottom")),
        room: document.getElementById("messages").style.getPropertyValue("--under-bottom-float"),
        // A message does not take the list's own properties.
        handedDown: getComputedStyle(document.getElementById("m0")).getPropertyValue("--under-bottom"),
        marks: document.querySelectorAll("[data-underlay-settling]").length,
      }
    })
    assert.deepEqual(found, {
      root: [],
      box: [],
      list: ["--under-bottom", "--under-bottom-float"],
      stack: ["--under-bottom-edge", "--under-bottom-radius"],
      room: `${ROOM}px`,
      handedDown: "",
      marks: 0,
    })
  })

  await t.test("a size that changes is written once, and a look that finds nothing new writes nothing", async () => {
    await fresh()
    const writes = await page.evaluate(async () => {
      const list = document.getElementById("messages")
      let count = 0
      const set = list.style.setProperty.bind(list.style)
      list.style.setProperty = (...args) => (count++, set(...args))
      const events = []
      window.addEventListener("joseph:underlay", () => events.push(count))
      const frame = () => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))
      window.underlay.updated()
      await frame()
      const idle = [count, events.length]
      document.getElementById("box").style.height = "90px"
      await frame()
      return {idle, grown: [count, events.length], bottom: list.style.getPropertyValue("--under-bottom")}
    })
    assert.deepEqual(writes.idle, [0, 0])
    // Only the stack's height changed, and the lists were told once.
    assert.deepEqual(writes.grown, [1, 1])
    assert.equal(writes.bottom, "106px")
  })

  await t.test("a reader scrolled back is left where they are", async () => {
    await fresh()
    await page.evaluate(() => (document.getElementById("messages").scrollTop = 100))
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))))
    await show(true)
    await finish()
    assert.equal(await top(), 100)
    await show(false)
    await finish()
    assert.equal(await top(), 100)
  })

  await t.test("a flicker of busy and idle stacks nothing and ends at the end", async () => {
    await fresh()
    const idle = await padding()
    const counts = await page.evaluate(async () => {
      const seen = []
      for (const shown of [true, false, true, false, true]) {
        await window.change(shown)
        // Each is turned back when it is 30 ms on its way.
        for (const run of window.hold()) run.currentTime = 30
        await window.frame()
        seen.push(window.moving().length)
      }
      return seen
    })
    // At most the room's slide and the line's four properties (opacity,
    // translate, scale and, on the way out, visibility) at once: a
    // transition turned back replaces the one before.
    assert.ok(counts.every(count => count > 0 && count <= 5), `animations stacked: ${counts}`)
    await finish()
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
