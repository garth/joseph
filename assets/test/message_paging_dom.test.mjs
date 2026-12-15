// The conversation drawn a page at a time, in a real browser: the
// `ScrollBottom` hook (assets/js/hooks.js) on a list with `data-earlier`,
// whose first item is the line that loads earlier messages, and the click
// on a reply's quote (assets/js/reply.js). The page stands in for
// LiveView: `above` puts items in above the first, as a stream does with
// `at: 0`, and the hook's `js().push` and `handleEvent` are the test's own.
//
// It needs playwright-core in dev/screenshots/node_modules (run.sh there
// installs it, or `npm install --prefix dev/screenshots`) and a Chromium:
// CHROMIUM_PATH, or the newest in ~/.cache/ms-playwright. Without either
// it is skipped, saying why. DOM_TEST_BROWSER=webkit runs it in
// Playwright's WebKit, the engine of every browser on an iPhone, which
// does not keep a scrolled list in place by itself as Chromium does.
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

const engine = process.env.DOM_TEST_BROWSER === "webkit" ? "webkit" : "chromium"
const chrome = chromiumPath()
const skip = !existsSync(driver)
  ? "playwright-core is not installed in dev/screenshots"
  : engine === "chromium" && !chrome
    ? "no Chromium found; set CHROMIUM_PATH"
    : false

const ORIGIN = "http://joseph.test"

// Each item is 80 pixels tall with 14 below it, in a list 300 tall.
const STEP = 94

const PAGE = `<!doctype html>
<html><head><style>
  body { margin: 0; }
  #messages { height: 300px; overflow-y: auto; }
  #messages > * { height: 80px; }
  #messages > :not(:last-child) { margin-bottom: 14px; }
  #messages > [data-motion-skip] { height: 40px; }
  #messages-empty { display: none; }
</style></head><body>
<div id="messages" tabindex="-1" data-motion="off" data-jump="jump" data-filter="all" data-earlier="true">
  <div id="messages-empty" data-motion-skip>Nothing yet.</div>
</div>
<div id="jump"><button data-label="Go to the latest message"><span data-count hidden></span></button></div>
<script type="module">
  import {ScrollBottom} from "/js/hooks.js"
  import {followReply} from "/js/reply.js"
  document.addEventListener("click", followReply)
  const list = document.getElementById("messages")

  // Message number n. One with \`quotes\` begins with a reply's quote that
  // leads to that message.
  function make(n, quotes) {
    const el = document.createElement("div")
    el.id = "messages-" + n
    el.setAttribute("data-phx-stream", "0")
    el.textContent = "message " + n
    if (quotes != null) {
      const link = document.createElement("a")
      link.id = "quote-" + n
      link.href = "/history/1?at=" + quotes
      link.dataset.replyTo = "messages-" + quotes
      link.textContent = "in reply to"
      el.prepend(link)
    }
    return el
  }
  function line() {
    const el = document.createElement("div")
    el.id = "messages-earlier"
    el.setAttribute("data-phx-stream", "0")
    el.setAttribute("data-motion-skip", "")
    el.innerHTML = '<button id="messages-earlier-button">Earlier messages</button>'
    return el
  }

  window.pushes = []
  window.answer = null
  // Messages \`from\` to \`to\`, under the line when there are earlier ones.
  window.load = (from, to, {earlier = true, quote = null} = {}) => {
    list.dataset.earlier = String(earlier)
    if (earlier) list.appendChild(line())
    for (let n = from; n <= to; n++) list.appendChild(make(n, quote && quote[0] === n ? quote[1] : null))
    window.hook = Object.assign(Object.create(ScrollBottom), {
      el: list,
      js: () => ({push: (el, event, opts) => window.pushes.push([el.id, event, opts.value])}),
      handleEvent: (name, fn) => (window.answer = fn),
    })
    window.hook.mounted()
  }
  // What LiveView does with a page of earlier messages: the line is
  // taken away first, each message goes in at the head, newest first, and
  // a new line goes in above them unless that was the last page.
  window.above = (from, to, {earlier = true} = {}) => {
    const old = document.getElementById("messages-earlier")
    if (old) old.remove()
    list.dataset.earlier = String(earlier)
    for (let n = to; n >= from; n--) list.insertBefore(make(n), list.firstElementChild)
    if (earlier) list.insertBefore(line(), list.firstElementChild)
    window.hook.updated()
  }
  window.topOf = id => Math.round(document.getElementById(id).getBoundingClientRect().top)
  window.frames = count =>
    new Promise(resolve => {
      const step = () => (count-- > 0 ? requestAnimationFrame(step) : resolve())
      step()
    })
  window.ready = true
</script>
</body></html>`

test("the conversation a page at a time, in a browser", {skip}, async t => {
  const {chromium, webkit} = await import(pathToFileURL(driver).href)
  const browser = engine === "webkit" ? await webkit.launch() : await chromium.launch({executablePath: chrome})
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
    if (pathname.startsWith("/history/")) return route.fulfill({contentType: "text/html", body: "<p id=history>History</p>"})
    return route.fulfill({status: 404, body: ""})
  })

  const fresh = async (from, to, opts = {}) => {
    await page.goto(`${ORIGIN}/`)
    await page.waitForFunction(() => window.ready === true)
    await page.evaluate(([from, to, opts]) => window.load(from, to, opts), [from, to, opts])
    await page.evaluate(() => window.frames(2))
  }
  const scrollTo = async top => {
    await page.evaluate(top => (document.getElementById("messages").scrollTop = top), top)
    await page.evaluate(() => window.frames(2))
  }
  const above = (from, to, opts = {}) => page.evaluate(([from, to, opts]) => window.above(from, to, opts), [from, to, opts])
  const top = id => page.evaluate(id => window.topOf(id), id)
  const pushes = () => page.evaluate(() => window.pushes)
  const scrollTop = () => page.evaluate(() => Math.round(document.getElementById("messages").scrollTop))
  const count = () =>
    page.evaluate(() => {
      const el = document.querySelector("#jump [data-count]")
      return el.hidden ? 0 : Number(el.textContent)
    })

  await t.test("the list starts at its end and asks for nothing", async () => {
    await fresh(101, 130)
    assert.equal(await page.evaluate(() => { const l = document.getElementById("messages"); return l.scrollHeight - l.scrollTop - l.clientHeight }), 0)
    assert.deepEqual(await pushes(), [])
  })

  await t.test("near the head of the list the line is pressed, once", async () => {
    await fresh(101, 130)
    // Still more than a list and a half from the head.
    await scrollTo(1000)
    assert.deepEqual(await pushes(), [])
    await scrollTo(400)
    assert.deepEqual(await pushes(), [["messages-earlier-button", "earlier", {by: "scroll"}]])
    // More scrolling before the answer comes does not press it again.
    await scrollTo(300)
    await scrollTo(100)
    assert.equal((await pushes()).length, 1)
  })

  await t.test("messages added above leave the reader where they are, and are not counted as new", async () => {
    await fresh(101, 130)
    await scrollTo(400)
    const before = await top("messages-105")
    await above(81, 100)
    await page.evaluate(() => window.frames(2))
    assert.equal(await top("messages-105"), before)
    assert.equal(await scrollTop(), 400 + 20 * STEP)
    assert.equal(await count(), 0)
    // The line is first, above what came.
    assert.equal(await page.evaluate(() => document.getElementById("messages").firstElementChild.id), "messages-earlier")
  })

  await t.test("the same at the very head of the list, where no browser keeps the place by itself", async () => {
    await fresh(101, 130)
    await scrollTo(0)
    const before = await top("messages-101")
    await above(81, 100)
    await page.evaluate(() => window.frames(2))
    assert.equal(await top("messages-101"), before)
  })

  await t.test("the last page takes the line away, and the reader is still where they were", async () => {
    await fresh(21, 50)
    await scrollTo(300)
    const before = await top("messages-25")
    await above(1, 20, {earlier: false})
    await page.evaluate(() => window.frames(2))
    assert.equal(await top("messages-25"), before)
    assert.equal(await page.evaluate(() => document.getElementById("messages-earlier")), null)
    // And nothing more is asked for, however near the head.
    const asked = (await pushes()).length
    await scrollTo(0)
    assert.equal((await pushes()).length, asked)
  })

  await t.test("a reader who pressed the line with the keyboard keeps the focus on the new line", async () => {
    await fresh(101, 130)
    await scrollTo(0)
    await page.evaluate(() => document.getElementById("messages-earlier-button").focus({preventScroll: true}))
    const before = await top("messages-101")
    await above(81, 100)
    assert.equal(await page.evaluate(() => document.activeElement.id), "messages-earlier-button")
    assert.ok(await page.evaluate(() => document.activeElement.isConnected))
    // The focus did not scroll the list to the line.
    assert.equal(await top("messages-101"), before)
    // With the last page there is no line, and the list has the focus.
    await above(61, 80, {earlier: false})
    assert.equal(await page.evaluate(() => document.activeElement.id), "messages")
  })

  await t.test("a new message that comes while the reader is back is still counted", async () => {
    await fresh(101, 130)
    await scrollTo(400)
    await above(81, 100)
    await page.evaluate(() => {
      const list = document.getElementById("messages")
      const el = document.createElement("div")
      el.id = "messages-131"
      el.setAttribute("data-phx-stream", "0")
      list.appendChild(el)
      window.hook.updated()
    })
    assert.equal(await count(), 1)
  })

  await t.test("a reader still near the head after a page came is given the next one", async () => {
    await fresh(101, 130)
    await scrollTo(100)
    assert.equal((await pushes()).length, 1)
    // A page of two short of filling the room above.
    await above(99, 100)
    assert.equal((await pushes()).length, 2)
  })

  await t.test("a list at its end stays there when messages come in above", async () => {
    await fresh(128, 130)
    await above(108, 127)
    await page.evaluate(() => window.frames(3))
    assert.equal(await page.evaluate(() => { const l = document.getElementById("messages"); return Math.round(l.scrollHeight - l.scrollTop - l.clientHeight) }), 0)
  })

  await t.test("a reply's quote to a message that is not loaded asks for it, and goes to it when it comes", async () => {
    await fresh(101, 130, {quote: [130, 60]})
    await page.locator("#quote-130").click()
    assert.equal(new URL(page.url()).pathname, "/")
    assert.deepEqual(await pushes(), [["quote-130", "show_message", {seq: 60}]])

    await above(55, 100)
    await page.evaluate(() => window.answer({seq: 60, shown: true}))
    await page.waitForFunction(() => {
      const list = document.getElementById("messages").getBoundingClientRect()
      const target = document.getElementById("messages-60").getBoundingClientRect()
      return target.top >= list.top && target.bottom <= list.bottom
    })
    assert.equal(await page.evaluate(() => document.getElementById("messages-60").dataset.replyFlash), "true")
    assert.equal(await page.evaluate(() => document.activeElement.id), "messages-60")
  })

  await t.test("a quote whose message the list cannot show leads to the History page", async () => {
    await fresh(101, 130, {quote: [130, 60]})
    await page.locator("#quote-130").click()
    await page.evaluate(() => window.answer({seq: 60, shown: false}))
    await page.waitForSelector("#history")
    assert.equal(new URL(page.url()).search, "?at=60")
  })

  await t.test("a quote to a message on the page goes to it and asks nothing", async () => {
    await fresh(101, 130, {quote: [130, 103]})
    await page.locator("#quote-130").click()
    await page.waitForFunction(() => document.getElementById("messages-103").dataset.replyFlash === "true")
    assert.deepEqual(await pushes(), [])
  })

  await t.test("with nothing earlier to load, a quote to a message that is not there is a plain link", async () => {
    await fresh(101, 130, {earlier: false, quote: [130, 60]})
    await page.locator("#quote-130").click()
    await page.waitForSelector("#history")
    assert.equal(new URL(page.url()).search, "?at=60")
  })
})
