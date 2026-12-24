// The reload after an update (JosephWeb.StalePage's joseph:reload event,
// assets/js/stale_page.js) in a real browser: the page loads its own
// address again as it is then, fragment included, without a second entry
// in the history, and only once for a version.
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

// What app.js does with the mark and the event.
const PAGE = `<!doctype html>
<html><head></head><body>
<script type="module">
  const {onReload, takeReloaded} = await import("/js/stale_page.js")
  const {reloaded, address} = takeReloaded(window.location.href)
  if (address) window.history.replaceState(window.history.state, "", address)
  window.addEventListener("phx:joseph:reload", onReload(reloaded, () => Boolean(window.busy)))
  window.reloaded = reloaded
  window.loads = Number(sessionStorage.getItem("loads") || 0) + 1
  sessionStorage.setItem("loads", window.loads)
  window.ready = true
</script>
</body></html>`

async function open(t) {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const context = await browser.newContext()
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/js/stale_page.js") {
      return route.fulfill({contentType: "text/javascript", body: readFileSync(join(js, "stale_page.js"), "utf8")})
    }
    if (pathname === "/page") return route.fulfill({contentType: "text/html", body: PAGE})
    return route.fulfill({contentType: "text/html", body: "<!doctype html><p>before</p>"})
  })
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  return page
}

const tell = (page, version) =>
  page.evaluate(v => window.dispatchEvent(new CustomEvent("phx:joseph:reload", {detail: {version: v}})), version)

test("the page reloads in place, with the fragment it has now", {skip}, async t => {
  // Review of #229, findings 9 and 11: the server's redirect used the
  // address the page connected with, which lacked a fragment set since,
  // and it added an entry to the history, so Back went to the same page.
  const page = await open(t)
  await page.goto(`${ORIGIN}/before`)
  await page.goto(`${ORIGIN}/page?x=1`)
  await page.waitForFunction(() => window.ready)
  await page.evaluate(() => (window.location.hash = "#history-end-mark"))
  const entries = await page.evaluate(() => history.length)

  await Promise.all([page.waitForURL(/_reloaded=v2/, {waitUntil: "commit"}), tell(page, "v2")])
  await page.waitForFunction(() => window.ready && window.loads === 2)
  assert.equal(await page.evaluate(() => window.reloaded), "v2")
  assert.equal(await page.evaluate(() => location.pathname + location.search + location.hash), "/page?x=1#history-end-mark")
  assert.equal(await page.evaluate(() => history.length), entries)

  // Back leaves the page, rather than going to it again.
  await page.goBack()
  assert.equal(new URL(page.url()).pathname, "/page")
  assert.equal(new URL(page.url()).hash, "")
  await page.goBack()
  assert.equal(new URL(page.url()).pathname, "/before")
})

test("a page reloaded for a version is not reloaded for it again", {skip}, async t => {
  const page = await open(t)
  await page.goto(`${ORIGIN}/page?_reloaded=v2`)
  await page.waitForFunction(() => window.ready)
  await tell(page, "v2")
  // Nor for anything that is not a version.
  await tell(page, 8)
  await page.waitForTimeout(300)
  assert.equal(await page.evaluate(() => window.loads), 1)
  assert.equal(page.url(), `${ORIGIN}/page`)
})

test("the reload waits while the page is busy", {skip}, async t => {
  // The assistant gesture wakes a page that slept through an update: its
  // dictation has begun when the page reconnects and is told to reload.
  const page = await open(t)
  await page.goto(`${ORIGIN}/page`)
  await page.waitForFunction(() => window.ready)
  await page.evaluate(() => (window.busy = true))
  await tell(page, "v2")
  await page.waitForTimeout(2_500)
  assert.equal(await page.evaluate(() => window.loads), 1)

  await Promise.all([
    page.waitForURL(/_reloaded=v2/, {waitUntil: "commit"}),
    page.evaluate(() => (window.busy = false)),
  ])
  await page.waitForFunction(() => window.ready && window.loads === 2)
})
