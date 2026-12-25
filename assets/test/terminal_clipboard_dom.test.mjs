// The page's terminal and the browser's clipboard. A program in the
// terminal can send an OSC 52 sequence, which asks a terminal to set the
// clipboard or to say what is on it. ghostty-web must do neither: what
// the user copies in the program arrives by the server
// (`Joseph.Terminal`), and only a selection made in the page itself is
// written by ghostty-web. Look here after updating ghostty-web.
//
// It needs playwright-core in dev/screenshots/node_modules
// (`npm install --prefix dev/screenshots`) and a Chromium: CHROMIUM_PATH,
// or the newest in ~/.cache/ms-playwright. Without either it is skipped,
// saying why.
import {test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {homedir} from "node:os"
import {basename, join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"

const root = fileURLToPath(new URL("../..", import.meta.url))
const vendor = join(root, "assets", "vendor", "ghostty-web")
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

const PAGE = `<!doctype html><html><body><div id="screen"></div><script type="module">
  import {init, Terminal} from "/ghostty-web/ghostty-web.js"
  window.written = []
  window.read = 0
  window.said = []
  const clipboard = {
    writeText: async text => { window.written.push(text) },
    write: async () => { window.written.push("write") },
    readText: async () => { window.read++; return "what the user copied" },
    read: async () => { window.read++; return [] },
  }
  Object.defineProperty(navigator, "clipboard", {value: clipboard})
  document.addEventListener("copy", () => window.written.push("copy event"))
  await init()
  window.term = new Terminal({cols: 80, rows: 10})
  window.term.open(document.getElementById("screen"))
  window.term.onData(data => window.said.push(data))
  window.ready = true
</script></body></html>`

test("OSC 52 neither sets nor reads the clipboard, and a selection in the page copies", {skip}, async () => {
  const {chromium} = await import(pathToFileURL(driver))
  const browser = await chromium.launch({executablePath: chrome})
  try {
    const page = await browser.newPage()
    await page.route("**/*", route => {
      const {pathname} = new URL(route.request().url())
      if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
      const file = join(vendor, basename(pathname))
      if (!existsSync(file)) return route.fulfill({status: 404})
      return route.fulfill({contentType: "text/javascript", body: readFileSync(file)})
    })
    // The clipboard is there on a secure origin only, so on localhost.
    await page.goto("http://localhost/")
    await page.waitForFunction(() => window.ready === true)

    const frames = () => page.evaluate(() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))))

    await page.evaluate(() => {
      const text = btoa("planted")
      for (const target of ["c", "p", "s", ""]) {
        window.term.write(`\x1b]52;${target};${text}\x07`)
        window.term.write(`\x1b]52;${target};${text}\x1b\\`)
        window.term.write(`\x1b]52;${target};?\x07`)
      }
      window.term.write("\r\nword")
    })
    await frames()
    await page.waitForTimeout(200)

    assert.deepEqual(await page.evaluate(() => window.written), [])
    assert.equal(await page.evaluate(() => window.read), 0)
    assert.deepEqual(await page.evaluate(() => window.said), [])

    // The control: the same page does copy what the user selects in it.
    const box = await page.locator("#screen canvas").boundingBox()
    await page.mouse.dblclick(box.x + (box.width / 80) * 1.5, box.y + (box.height / 10) * 1.5)
    await page.waitForFunction(() => window.written.includes("word"))
  } finally {
    await browser.close()
  }
})
