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
  const composer = Object.create(Composer)
  composer.el = document.getElementById("message-body")
  composer.handlers = {}
  composer.handleEvent = (name, fun) => (composer.handlers[name] = fun)
  composer.pushEvent = () => {}
  composer.mounted()
  // What the server says once it has taken the message.
  window.sent = () => composer.handlers["composer:clear"]()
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
    const shared = () => a.evaluate(() => JSON.parse(localStorage.getItem("joseph:message"))?.text ?? null)
    await b.evaluate(() => window.sent())
    // The copy was a's, so it stays for a new tab.
    assert.equal(await shared(), "a again")
    await a.evaluate(() => window.sent())
    assert.equal(await shared(), null)
    assert.equal(await box(await tab(context)), "")
  })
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
