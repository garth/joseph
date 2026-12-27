// The conversation's motion in a real browser: the `ScrollBottom` hook
// (assets/js/hooks.js) on a list with `data-motion`, which hands the
// motion to `ListMotion` (assets/js/list_motion.js, shared with the task
// list) and keeps to the list's end while a message grows in. The page
// stands in for LiveView, as in task_motion_dom.test.mjs: a patch takes
// every item of the stream out, puts back the ones it keeps and calls the
// hook's `updated`.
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

const PAGE = `<!doctype html>
<html><head><style>
  body { margin: 0; }
  #messages { height: 300px; overflow-y: auto; }
  #messages > * { height: 80px; }
  #messages > :not(:last-child) { margin-bottom: 14px; }
  #messages > .tall { height: 200px; }
  [data-motion-skip] { display: none; }
</style></head><body>
<div id="messages" data-motion="on" data-jump="jump" data-filter="all">
  <div id="messages-empty" data-motion-skip>Nothing yet.</div>
</div>
<div id="jump"><button data-label="Go to the latest message"><span data-count hidden></span></button></div>
<script type="module">
  import {ScrollBottom} from "/js/hooks.js"
  const list = document.getElementById("messages")

  // An item is "id", "id:own" (the reader's own) or "id:tall".
  function make(spec) {
    const [id, kind] = spec.split(":")
    const el = document.createElement("div")
    el.id = id
    if (kind === "own") el.dataset.own = ""
    if (kind === "tall") el.className = "tall"
    el.innerHTML = '<button id="' + id + '-reply">' + id + '</button>'
    return el
  }

  function place(specs) {
    for (const el of Array.from(list.children)) {
      if (el.hasAttribute("data-phx-stream")) el.remove()
    }
    for (const spec of specs) {
      const id = spec.split(":")[0]
      const el = window.kept.get(id) || make(spec)
      el.setAttribute("data-phx-stream", "0")
      window.kept.set(id, el)
      list.appendChild(el)
    }
    for (const id of Array.from(window.kept.keys())) {
      if (!specs.some(spec => spec.split(":")[0] === id)) window.kept.delete(id)
    }
  }

  window.kept = new Map()
  window.load = (specs) => {
    place(specs)
    window.hook = Object.assign(Object.create(ScrollBottom), {el: list})
    window.hook.mounted()
  }
  window.patch = (specs) => {
    place(specs)
    window.hook.updated()
  }
  window.order = () =>
    Array.from(list.children)
      .filter(el => !el.hasAttribute("data-motion-skip"))
      .map(el => (el.hasAttribute("data-ghost") ? "ghost" : el.id))
  window.moving = () =>
    document.getAnimations().map(a => [a.id, a.effect.target.hasAttribute("data-ghost") ? "ghost" : a.effect.target.id])
  window.gap = () => list.scrollHeight - list.scrollTop - list.clientHeight
  // The distance from the end at each frame for a while.
  window.watch = (ms) =>
    new Promise(resolve => {
      const gaps = []
      const start = performance.now()
      const frame = () => {
        gaps.push(window.gap())
        if (performance.now() - start < ms) requestAnimationFrame(frame)
        else resolve(gaps)
      }
      requestAnimationFrame(frame)
    })
  window.ready = true
</script>
</body></html>`

test("the conversation's motion in a browser", {skip}, async t => {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const page = await browser.newPage()
  page.setDefaultTimeout(5_000)

  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    if (pathname.startsWith("/js/")) {
      // The app's modules import one another with and without `.js`.
      const file = [join(js, pathname.slice(4)), join(js, pathname.slice(4) + ".js")].find(existsSync)
      if (file) return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })

  const fresh = async (specs, motion = "on") => {
    await page.emulateMedia({reducedMotion: "no-preference"})
    await page.goto(`${ORIGIN}/`)
    await page.waitForFunction(() => window.ready === true)
    await page.evaluate(m => (document.getElementById("messages").dataset.motion = m), motion)
    await page.evaluate(specs => window.load(specs), specs)
  }
  const patch = specs => page.evaluate(specs => window.patch(specs), specs)
  const order = () => page.evaluate(() => window.order())
  const moving = () => page.evaluate(() => window.moving())
  const gap = () => page.evaluate(() => window.gap())
  const count = () =>
    page.evaluate(() => {
      const el = document.querySelector("#jump [data-count]")
      return el.hidden ? 0 : Number(el.textContent)
    })
  // Waits until every animation has ended and the page has been drawn
  // again. A fixed time was too short on a busy machine.
  const settle = async () => {
    await page.waitForFunction(() => document.getAnimations().length === 0)
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))))
  }
  const conversation = ["a", "b", "c", "d", "e"]

  await t.test("the first load moves nothing and starts at the end", async () => {
    await fresh(conversation)
    assert.deepEqual(await moving(), [])
    assert.equal(await gap(), 0)
  })

  await t.test("a new message grows in, and the list keeps to its end as it does", async () => {
    await fresh(conversation)
    const before = await page.evaluate(() => document.getElementById("messages").scrollTop)
    // Slowed down, so that a late frame on a busy machine is not a jump.
    await page.evaluate(conversation => {
      window.patch([...conversation, "f:tall"])
      document.getAnimations().forEach(run => (run.playbackRate = 0.25))
    }, conversation)
    assert.deepEqual(await moving(), [["message-enter", "f"]])
    // Frame by frame, the list stays at the end of what is laid out, which
    // starts where the list ended before the message came (its room and the
    // gap above it are taken back) and opens smoothly to the whole of it.
    const frames = await page.evaluate(
      () =>
        new Promise(resolve => {
          const list = document.getElementById("messages")
          const seen = []
          const start = performance.now()
          const frame = () => {
            seen.push([list.scrollTop, window.hook.endTop()])
            if (performance.now() - start < 1100) requestAnimationFrame(frame)
            else resolve(seen)
          }
          requestAnimationFrame(frame)
        }),
    )
    const tops = frames.map(([top]) => top)
    assert.ok(tops[0] - before < 30, `the list jumped from ${before} to ${tops[0]}`)
    assert.ok(
      tops.every((top, i) => i === 0 || top >= tops[i - 1]),
      `the list did not open steadily: ${tops}`,
    )
    assert.ok(
      frames.slice(1).every(([top, end]) => Math.abs(end - top) <= 1),
      `the list left its end: ${JSON.stringify(frames)}`,
    )
    assert.equal(await gap(), 0)
    assert.equal(tops.at(-1), before + 14 + 200)
  })

  await t.test("a patch that changes nothing while a message grows in does not stop the list following it", async () => {
    await fresh(conversation)
    const before = await page.evaluate(() => document.getElementById("messages").scrollTop)
    // LiveView often patches again straight after a message comes (the
    // composer cleared, the status changed), which calls `updated` with
    // nothing new to animate.
    await page.evaluate(async conversation => {
      window.patch([...conversation, "f:tall"])
      await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))
      window.patch([...conversation, "f:tall"])
    }, conversation)
    await settle()
    assert.equal(await gap(), 0)
    assert.equal(await page.evaluate(() => document.getElementById("messages").scrollTop), before + 14 + 200)
  })

  await t.test("two messages arriving one after the other both end at the end", async () => {
    await fresh(conversation)
    await page.evaluate(async conversation => {
      window.patch([...conversation, "f:tall"])
      await new Promise(r => setTimeout(r, 60))
      window.patch([...conversation, "f:tall", "g:tall"])
    }, conversation)
    await settle()
    assert.equal(await gap(), 0)
  })

  await t.test("a message that grows after it came in (a picture loading) keeps the list at its end", async () => {
    await fresh(conversation)
    await patch([...conversation, "f"])
    await settle()
    assert.equal(await gap(), 0)
    await page.evaluate(() => (document.getElementById("f").style.height = "260px"))
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))))
    assert.equal(await gap(), 0)
    // An earlier message growing moves the end too.
    await page.evaluate(() => (document.getElementById("c").style.height = "180px"))
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))))
    assert.equal(await gap(), 0)
  })

  await t.test("a message that grows while the reader is scrolled back leaves them where they are", async () => {
    await fresh(conversation)
    await page.evaluate(() => (document.getElementById("messages").scrollTop = 0))
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))))
    await page.evaluate(() => (document.getElementById("e").style.height = "260px"))
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))))
    assert.equal(await page.evaluate(() => document.getElementById("messages").scrollTop), 0)
  })

  await t.test("a reader who scrolls back while a message grows in is left there", async () => {
    await fresh(conversation)
    await patch([...conversation, "f:tall"])
    const top = await page.evaluate(async () => {
      const list = document.getElementById("messages")
      await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)))
      list.scrollTop = 0
      await window.watch(350)
      return list.scrollTop
    })
    assert.equal(top, 0)
  })

  await t.test("the last message leaving shrinks away with the list at its end", async () => {
    await fresh([...conversation, "f:tall"])
    const before = await page.evaluate(() => document.getElementById("messages").scrollTop)
    await patch(conversation)
    assert.deepEqual(await moving(), [["message-leave", "ghost"]])
    await settle()
    assert.deepEqual(await order(), conversation)
    assert.equal(await gap(), 0)
    assert.equal(await page.evaluate(() => document.getElementById("messages").scrollTop), before - 14 - 200)
  })

  await t.test("the reader's own message grows in too", async () => {
    await fresh(conversation)
    await patch([...conversation, "mine:own"])
    assert.deepEqual(await moving(), [["message-enter", "mine"]])
  })

  await t.test("a reader scrolled back stays where they are, and the message is counted", async () => {
    await fresh(conversation)
    await page.evaluate(() => (document.getElementById("messages").scrollTop = 0))
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))))
    await patch([...conversation, "f"])
    const tops = await page.evaluate(async () => {
      await window.watch(300)
      return document.getElementById("messages").scrollTop
    })
    assert.equal(tops, 0)
    assert.equal(await count(), 1)
  })

  await t.test("a message that leaves shrinks away, and its copy is not counted", async () => {
    await fresh(conversation)
    await page.evaluate(() => (document.getElementById("messages").scrollTop = 0))
    await page.evaluate(() => new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r))))
    await patch(["a", "c", "d", "e"])
    assert.deepEqual(await order(), ["a", "ghost", "c", "d", "e"])
    assert.deepEqual(await moving(), [["message-leave", "ghost"]])
    assert.equal(await count(), 0)
    await settle()
    assert.deepEqual(await order(), ["a", "c", "d", "e"])
  })

  await t.test("a conversation the server reads afresh moves nothing", async () => {
    await fresh(conversation, "off")
    await patch(["x", "y"])
    assert.deepEqual(await moving(), [])
    assert.equal(await gap(), 0)
  })

  await t.test("reduced motion moves nothing and goes straight to the end", async () => {
    await fresh(conversation)
    await page.emulateMedia({reducedMotion: "reduce"})
    await patch([...conversation, "f:tall"])
    assert.deepEqual(await moving(), [])
    assert.equal(await gap(), 0)
  })
})
