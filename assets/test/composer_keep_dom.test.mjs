// The message box's draft (the Composer hook's data-keep, in
// assets/js/hooks.js) in a real browser, with two tabs of one browser: a
// reload brings back the tab's own text, never another tab's, and a tab
// with none of its own starts with the last text kept.
//
// It needs playwright-core in dev/screenshots/node_modules and a Chromium,
// as ptt_dom.test.mjs does, and is skipped without either.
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
<html><head></head><body>
<form id="message-form"><textarea id="message-body" data-keep="joseph:message"></textarea></form>
<script type="module">
  const {Composer} = await import("/js/hooks.js")
  const {ReplyLine} = await import("/js/reply.js")
  const composer = Object.create(Composer)
  composer.el = document.getElementById("message-body")
  composer.handlers = {}
  composer.handleEvent = (name, fun) => (composer.handlers[name] = fun)
  window.pushed = []
  composer.pushEvent = (name, payload) => window.pushed.push([name, payload])
  composer.mounted()
  // What the server says once it has taken the message.
  window.sent = () => composer.handlers["composer:clear"]()
  window.reconnected = () => composer.reconnected()
  window.lose = key => ReplyLine.disconnected.call({el: {dataset: {key}}})
  window.ready = true
</script>
</body></html>`

async function browser(t) {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const context = await browser.newContext()
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    if (pathname.startsWith("/js/")) {
      const file = [join(js, pathname.slice(4)), join(js, pathname.slice(4) + ".js")].find(existsSync)
      if (file) return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  return context
}

async function tab(context) {
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.ready)
  return page
}

async function reload(page) {
  await page.reload()
  await page.waitForFunction(() => window.ready)
}

const box = page => page.inputValue("#message-body")

// Waits until a tab sees `text` as the copy the tabs share (null for no
// copy). What one tab writes in local storage reaches the others a moment
// later, and until then they act on the old copy.
const sees = (page, text) =>
  page.waitForFunction(
    text => (JSON.parse(localStorage.getItem("joseph:message:shared"))?.text ?? null) === text,
    text,
  )

test("each tab keeps its own draft", {skip}, async t => {
  const context = await browser(t)
  const a = await tab(context)
  const b = await tab(context)

  await t.test("a reload brings back the tab's own text, not the one typed last", async () => {
    await a.fill("#message-body", "from a")
    await b.fill("#message-body", "from b")
    await reload(a)
    assert.equal(await box(a), "from a")
    await reload(b)
    assert.equal(await box(b), "from b")
  })

  await t.test("a tab whose box is empty stays empty after a reload", async () => {
    await a.evaluate(() => window.sent())
    await reload(a)
    assert.equal(await box(a), "")
  })

  await t.test("a new tab starts with the text last kept", async () => {
    // As when the Android app is started again.
    const c = await tab(context)
    assert.equal(await box(c), "from b")
  })

  await t.test("a tab's sent message takes away only the copy it wrote", async () => {
    await a.fill("#message-body", "a again")
    const shared = () => a.evaluate(() => JSON.parse(localStorage.getItem("joseph:message:shared"))?.text ?? null)
    await sees(b, "a again")
    await b.evaluate(() => window.sent())
    // The copy was a's, so it stays for a new tab.
    assert.equal(await shared(), "a again")
    await a.evaluate(() => window.sent())
    assert.equal(await shared(), null)
    assert.equal(await box(await tab(context)), "")
  })
})

test("a tab that starts with another tab's text does not make it its own", {skip}, async t => {
  // Review of #229, finding 3: a tab that only opened took the copy over,
  // so the tab that wrote it could not take it away when it sent it, and
  // a later tab started with a message already sent.
  const context = await browser(t)
  const a = await tab(context)
  await a.fill("#message-body", "sent from a")
  const b = await tab(context)
  assert.equal(await box(b), "sent from a")
  // A reconnection draws the box again and changes nothing either.
  await b.evaluate(() => window.reconnected())
  await a.evaluate(() => window.sent())
  await sees(b, null)
  await b.close()
  assert.equal(await box(await tab(context)), "")
})

test("a draft kept before each tab had its own is still brought back", {skip}, async t => {
  const context = await browser(t)
  await context.addInitScript(() => {
    if (!sessionStorage.getItem("seeded")) {
      sessionStorage.setItem("seeded", "1")
      localStorage.setItem("joseph:message", "written by the old script")
    }
  })
  const page = await tab(context)
  assert.equal(await box(page), "written by the old script")
  await page.evaluate(() => window.sent())
  assert.equal(await page.evaluate(() => localStorage.getItem("joseph:message")), null)
})

test("an old draft that looks like the new kind is brought back whole", {skip}, async t => {
  // Review of #229, finding 4: any JSON with a text field was read as the
  // new kind of copy, and only its text came back.
  const old = '{"text":"draft","example":true}'
  const context = await browser(t)
  await context.addInitScript(text => {
    if (!sessionStorage.getItem("seeded")) {
      sessionStorage.setItem("seeded", "1")
      localStorage.setItem("joseph:message", text)
    }
  }, old)
  assert.equal(await box(await tab(context)), old)
})

test("a tab whose own copy cannot be written gets the newer text back", {skip}, async t => {
  // Review of #229, finding 5: the tab's own copy stayed at the text
  // before, and a reload brought that back over the newer one in local
  // storage.
  const context = await browser(t)
  const page = await tab(context)
  await page.fill("#message-body", "first")
  await page.evaluate(() => {
    const setItem = Storage.prototype.setItem
    Storage.prototype.setItem = function (key, value) {
      if (this === sessionStorage && key === "joseph:message") throw new DOMException("full", "QuotaExceededError")
      return setItem.call(this, key, value)
    }
  })
  await page.fill("#message-body", "first and second")
  await reload(page)
  assert.equal(await box(page), "first and second")
})

test("words offered for the box fill an empty one and leave a draft alone", {skip}, async t => {
  const page = await tab(await browser(t))
  const offer = text =>
    page.evaluate(
      text =>
        document
          .getElementById("message-body")
          .dispatchEvent(new CustomEvent("joseph:insert", {detail: {text, if_empty: true}})),
      text,
    )
  await offer("50 MB for both")
  assert.equal(await box(page), "50 MB for both")
  await page.fill("#message-body", "half a thought")
  await offer("50 MB for both")
  assert.equal(await box(page), "half a thought")
})

test("a reply is asked for again, once, when the connection comes back", {skip}, async t => {
  const page = await tab(await browser(t))
  await page.evaluate(() => window.lose("task:1:4"))
  await page.evaluate(() => window.reconnected())
  await page.evaluate(() => window.reconnected())
  assert.deepEqual(await page.evaluate(() => window.pushed), [["reply", {key: "task:1:4"}]])
})
