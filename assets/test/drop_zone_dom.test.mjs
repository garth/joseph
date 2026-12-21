// The drop zone's overlay (assets/js/drop_zone.js) in real browsers, with
// the drag events a browser sends: it shows while files are dragged over
// the zone or a child of it, and it goes when the drag leaves the window,
// on drop, dragend and Escape, when the window loses focus, and when the
// dragover events stop. A drag of text does nothing.
//
// It runs in Chromium and, when one is installed, WebKit. It needs
// playwright-core in dev/screenshots/node_modules (`npm install --prefix
// dev/screenshots`). Chromium is CHROMIUM_PATH or the newest in
// ~/.cache/ms-playwright, and WebKit is the one Playwright installed
// there (WEBKIT_PATH overrides it). A browser that is missing is skipped,
// saying why.
import {test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {homedir} from "node:os"
import {join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"

const root = fileURLToPath(new URL("../..", import.meta.url))
const js = join(root, "assets", "js")
const driver = join(root, "dev", "screenshots", "node_modules", "playwright-core", "index.mjs")
const cache = join(homedir(), ".cache", "ms-playwright")

function newest(prefix, ...rest) {
  if (!existsSync(cache)) return null
  return (
    readdirSync(cache)
      .filter(name => new RegExp(`^${prefix}-\\d+$`).test(name))
      .sort((a, b) => Number(b.split("-")[1]) - Number(a.split("-")[1]))
      .map(name => join(cache, name, ...rest))
      .find(existsSync) || null
  )
}

const chromium = process.env.CHROMIUM_PATH || newest("chromium", "chrome-linux64", "chrome")
const webkit = process.env.WEBKIT_PATH || newest("webkit", "pw_run.sh")

const BROWSERS = [
  ["chromium", chromium, "no Chromium found; set CHROMIUM_PATH"],
  ["webkit", webkit, "no WebKit found; run playwright install webkit"],
]

const ORIGIN = "http://joseph.test"

const PAGE = `<!doctype html>
<html><body>
<section id="zone" class="attach-drop" data-drop-label="Drop files">
  <p id="child"><span id="grandchild">text</span></p>
</section>
<section id="other" class="attach-drop"><p id="other-child">other</p></section>
<div id="outside">outside</div>
<script type="module">
  const {installDropZone, QUIET_MS} = await import("/js/drop_zone.js")
  window.QUIET_MS = QUIET_MS
  window.uninstall = installDropZone()
  window.drag = (type, selector, {files = true, related = null} = {}) => {
    const data = new DataTransfer()
    if (files) data.items.add(new File(["x"], "a.txt", {type: "text/plain"}))
    else data.setData("text/plain", "words")
    const target = document.querySelector(selector)
    target.dispatchEvent(new DragEvent(type, {
      bubbles: true, cancelable: true, dataTransfer: data,
      relatedTarget: related ? document.querySelector(related) : null,
    }))
  }
  window.over = () => [...document.querySelectorAll(".attach-drop-over")].map(el => el.id)
  window.ready = true
</script>
</body></html>`

async function open(t, name, executablePath) {
  const lib = await import(pathToFileURL(driver).href)
  const browser = await lib[name].launch({executablePath})
  t.after(() => browser.close())
  const page = await browser.newPage()
  page.setDefaultTimeout(5_000)
  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    if (pathname.startsWith("/js/")) {
      const file = join(js, pathname.slice(4))
      if (existsSync(file)) return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.ready)
  return page
}

const drag = (page, type, selector, options) =>
  page.evaluate(([t, s, o]) => window.drag(t, s, o), [type, selector, options])
const over = page => page.evaluate(() => window.over())

for (const [name, path, why] of BROWSERS) {
  const skip = !existsSync(driver) ? "playwright-core is not installed in dev/screenshots" : !path ? why : false

  test(`${name}: the overlay shows over the zone and over a child of it`, {skip}, async t => {
    const page = await open(t, name, path)
    await drag(page, "dragenter", "#zone")
    await drag(page, "dragover", "#zone")
    assert.deepEqual(await over(page), ["zone"])
    await drag(page, "dragleave", "#zone", {related: "#child"})
    await drag(page, "dragenter", "#grandchild")
    await drag(page, "dragover", "#grandchild")
    assert.deepEqual(await over(page), ["zone"])
    // A dragleave between two elements of the page is not the window's edge.
    await drag(page, "dragleave", "#grandchild", {related: "#child"})
    assert.deepEqual(await over(page), ["zone"])
  })

  test(`${name}: the overlay goes when the drag leaves the window`, {skip}, async t => {
    const page = await open(t, name, path)
    await drag(page, "dragover", "#child")
    assert.deepEqual(await over(page), ["zone"])
    await drag(page, "dragleave", "#child")
    assert.deepEqual(await over(page), [])
    // And comes back when the drag does.
    await drag(page, "dragover", "#child")
    assert.deepEqual(await over(page), ["zone"])
  })

  test(`${name}: the overlay moves with the drag and goes over the rest of the page`, {skip}, async t => {
    const page = await open(t, name, path)
    await drag(page, "dragover", "#child")
    await drag(page, "dragover", "#other-child")
    assert.deepEqual(await over(page), ["other"])
    await drag(page, "dragover", "#outside")
    assert.deepEqual(await over(page), [])
  })

  test(`${name}: the overlay goes on drop, dragend, Escape and blur`, {skip}, async t => {
    const page = await open(t, name, path)
    const ends = [
      () => drag(page, "drop", "#child"),
      () => drag(page, "dragend", "#child"),
      () => page.evaluate(() => document.dispatchEvent(new KeyboardEvent("keydown", {key: "Escape", bubbles: true}))),
      () => page.evaluate(() => window.dispatchEvent(new Event("blur"))),
    ]
    for (const end of ends) {
      await drag(page, "dragover", "#child")
      assert.deepEqual(await over(page), ["zone"])
      await end()
      assert.deepEqual(await over(page), [])
    }
  })

  test(`${name}: the overlay goes when the dragover events stop`, {skip}, async t => {
    const page = await open(t, name, path)
    await drag(page, "dragover", "#child")
    assert.deepEqual(await over(page), ["zone"])
    await page.waitForFunction(() => window.over().length === 0)
  })

  test(`${name}: a drag of text shows nothing`, {skip}, async t => {
    const page = await open(t, name, path)
    await drag(page, "dragover", "#child", {files: false})
    assert.deepEqual(await over(page), [])
  })
}
