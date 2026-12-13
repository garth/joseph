// The document viewer's hook (assets/js/markdown_viewer.js) in a real
// browser: Chromium, driven by playwright-core.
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

const ID = "0b0c4f0e-6a56-4f0e-9d0c-3d1f8a1b2c3d"
const ORIGIN = "http://joseph.test"

// The parts of the markdown_viewer component the hook reads.
const PAGE = `<!doctype html>
<html><body>
<main>
  <a id="notes" class="file-markdown" href="/files/${ID}/notes.md#md-end">Notes</a>
  <a id="percent" class="file-markdown" href="/files/${ID}/100%.md">A hundred</a>
</main>
<div id="markdown-viewer">
  <dialog id="dialog" aria-modal="true" aria-labelledby="title">
    <div>
      <h2 id="title" data-markdown-viewer-title>Document</h2>
      <p id="name" data-markdown-viewer-name hidden></p>
      <a id="raw" data-markdown-viewer-raw target="_blank">Raw</a>
      <a id="download" data-markdown-viewer-download download>Download</a>
      <button type="button" id="close" data-markdown-viewer-close>Close</button>
    </div>
    <div id="scroll" data-markdown-viewer-scroll tabindex="0" role="region" style="height: 200px; overflow-y: auto">
      <p id="status" data-markdown-viewer-status role="status"></p>
      <article id="body" data-markdown-viewer-body></article>
    </div>
  </dialog>
</div>
<script type="module">
  // The Android app's end of the bridge, which keeps what the page says.
  window.said = []
  window.JosephAndroid = {postMessage: text => window.said.push(JSON.parse(text))}
  import {MarkdownViewer} from "/js/markdown_viewer.js"
  import {watchAndroid} from "/js/android.js"
  watchAndroid()
  MarkdownViewer.mounted.call({el: document.getElementById("markdown-viewer")})
  window.mounted = true
</script>
</body></html>`

// The last heading comes after the last control in the document.
const NOTES = {
  name: "notes.md",
  title: "Notes",
  raw: `/files/${ID}/notes.md`,
  download: `/files/${ID}/notes.md?download=1`,
  size: 100,
  html:
    '<h1 id="md-notes">Notes</h1><p>See <a id="one" href="https://example.com/">one</a> and ' +
    '<a id="two" href="https://example.org/">two</a>.</p><pre id="code" tabindex="0"><code>x = 1</code></pre>' +
    '<h2 id="md-end">End</h2><p>Last words.</p>',
}

const PERCENT = {
  name: "100%.md",
  title: null,
  raw: `/files/${ID}/100%25.md`,
  download: `/files/${ID}/100%25.md?download=1`,
  size: 5,
  html: "<p>Full.</p>",
}

test("the document viewer in a browser", {skip}, async t => {
  const {chromium} = await import(pathToFileURL(driver).href)
  const browser = await chromium.launch({executablePath: chrome})
  t.after(() => browser.close())
  const page = await browser.newPage()
  page.setDefaultTimeout(5_000)

  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    if (pathname.startsWith("/js/")) {
      const file = join(js, pathname.slice(4))
      if (existsSync(file)) {
        return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
      }
    }
    if (pathname === `/documents/${ID}/notes.md`) return route.fulfill({json: NOTES})
    if (pathname === `/documents/${ID}/100%.md`) return route.fulfill({json: PERCENT})
    return route.fulfill({status: 404, body: ""})
  })

  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.mounted === true)
  const focused = () => page.evaluate(() => document.activeElement && document.activeElement.id)
  const inDialog = () =>
    page.evaluate(() => document.getElementById("dialog").contains(document.activeElement))

  await t.test("Tab stays in the dialog after a jump to the last heading", async () => {
    await page.click("#notes")
    await page.waitForFunction(() => document.activeElement && document.activeElement.id === "md-end")

    await page.keyboard.press("Tab")
    assert.equal(await inDialog(), true, "Tab left the dialog")
    assert.equal(await focused(), "raw")

    // Shift+Tab from the heading goes to the last control before it.
    await page.focus("#md-end")
    await page.keyboard.press("Shift+Tab")
    assert.equal(await focused(), "code")

    // And round the ends of the dialog's controls.
    await page.keyboard.press("Tab")
    assert.equal(await focused(), "raw")
    await page.keyboard.press("Shift+Tab")
    assert.equal(await focused(), "code")
    for (const id of ["raw", "download", "close", "scroll", "one", "two", "code", "raw"]) {
      if ((await focused()) !== id) await page.keyboard.press("Tab")
      assert.equal(await focused(), id)
    }

    await page.keyboard.press("Escape")
    assert.equal(await page.evaluate(() => document.getElementById("dialog").open), false)
    assert.equal(await focused(), "notes")
  })

  await t.test("the Android app's Back button closes the viewer", async () => {
    await page.evaluate(() => (window.said = []))
    await page.click("#notes")
    await page.waitForFunction(() => document.activeElement && document.activeElement.id === "md-end")
    assert.deepEqual(await page.evaluate(() => window.said), [{type: "viewers", open: true}])

    await page.evaluate(() => window.JosephAndroid.onmessage({data: JSON.stringify({type: "back"})}))
    assert.equal(await page.evaluate(() => document.getElementById("dialog").open), false)
    assert.equal(await focused(), "notes")
    assert.deepEqual(await page.evaluate(() => window.said.at(-1)), {type: "viewers", open: false})

    // With nothing open, Back goes back to the app.
    await page.evaluate(() => window.JosephAndroid.onmessage({data: JSON.stringify({type: "back"})}))
    assert.deepEqual(await page.evaluate(() => window.said.at(-1)), {type: "back-unhandled"})
  })

  await t.test("a file name with a % that begins no escape opens", async () => {
    await page.click("#percent")
    await page.waitForFunction(() => document.getElementById("body").textContent === "Full.")
    assert.equal(await page.textContent("#title"), "100%.md")
    assert.equal(await page.textContent("#status"), "")
    await page.keyboard.press("Escape")
  })
})
