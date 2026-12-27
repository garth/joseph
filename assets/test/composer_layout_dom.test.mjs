// The message box on a narrow screen (.composer-box in app.css, `place()`
// in the Composer hook), in a real browser with the app's own style sheet:
// text that fits stays beside the buttons, longer text goes above them
// across the whole width, and no button moves for it.
//
// It needs playwright-core and a Chromium, as busy_line_dom.test.mjs
// does, and is skipped without them. DOM_TEST_BROWSER=webkit runs it in
// Playwright's WebKit.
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
const LONG = "Could you look at the pricing page draft again and tell me whether the annual plan still shows the old discount? "

// app.css is served as it is written, without Tailwind, so the utilities
// the layout rests on are written out here: the sizes of the buttons and of
// the box, as composer/1 in JosephWeb.ComposerComponents has them.
const PAGE = `<!doctype html>
<html><head><style>
  *, ::before, ::after { box-sizing: border-box; }
  body { margin: 0; font: 14px/20px sans-serif; }
  button { padding: 0; border: 0; flex-shrink: 0; }
  form { position: absolute; right: 18px; bottom: 18px; left: 18px; display: flex; flex-wrap: wrap; align-items: flex-end; gap: 8px; }
  #reply { flex-basis: 100%; height: 20px; }
  .composer-box { display: flex; align-items: flex-end; min-width: 0; flex: 1; }
  .wrapper { display: flex; min-width: 0; flex: 1; }
  textarea { min-width: 0; min-height: 40px; flex: 1; margin: 0; border: 0; padding: 8px 4px 8px 14px; font: inherit; resize: none; outline: none; }
  .inside { width: 32px; height: 32px; margin: 4px 4px 4px 0; }
  #message-send { width: 40px; height: 40px; }
  @media (pointer: coarse) {
    textarea { min-height: 44px; padding-block: 10px; font-size: 16px; line-height: 23px; }
    .inside { width: 44px; height: 44px; margin: 0; }
    #message-send { width: 44px; height: 44px; }
  }
</style><link rel="stylesheet" href="/css/app.css"></head><body>
<form id="message-form">
  <div id="reply">Replying to: a message</div>
  <div id="message-box" class="composer-box">
    <div id="message-composer" class="wrapper"><textarea id="message-body" rows="1" data-max-lines="6" placeholder="Message the agent: logged, and delivered when it is ready"></textarea></div>
    <button type="button" id="attach-files" class="inside"></button>
    <button type="button" id="message-mic" class="inside"></button>
  </div>
  <button type="submit" id="message-send" class="composer-send"></button>
</form>
<script type="module">
  import {Composer} from "/js/hooks.js"
  document.getElementById("message-form").addEventListener("submit", event => event.preventDefault())
  const hook = Object.assign(Object.create(Composer), {el: document.getElementById("message-body"), handleEvent() {}, pushEvent() {}})
  hook.mounted()
  window.look = () => {
    const at = id => {
      const {left, top, width, height} = document.getElementById(id).getBoundingClientRect()
      return {left: Math.round(left), top: Math.round(top), width: Math.round(width), height: Math.round(height)}
    }
    const box = document.getElementById("message-body")
    return {
      buttons: Object.fromEntries(["attach-files", "message-mic", "message-send"].map(id => [id, at(id)])),
      form: at("message-form"),
      well: at("message-box"),
      box: at("message-body"),
      left: Math.round(box.scrollHeight - box.scrollTop - box.clientHeight),
      stacked: box.parentElement.classList.contains("stacked"),
      over: document.documentElement.scrollWidth - innerWidth,
    }
  }
  window.ready = true
</script>
</body></html>`

let shared
const launch = async () => {
  const {chromium, webkit} = await import(pathToFileURL(driver).href)
  return engine === "webkit" ? webkit.launch() : chromium.launch({executablePath: chrome})
}
test.after(async () => (await shared)?.close())

async function open(t, {width = 393, height = 852, touch = true} = {}) {
  const browser = await (shared ??= launch())
  const context = await browser.newContext({viewport: {width, height}, hasTouch: touch, isMobile: touch})
  t.after(() => context.close())
  const page = await context.newPage()
  page.setDefaultTimeout(8_000)
  await page.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE.replace("<head>", '<head><meta name="viewport" content="width=device-width">')})
    const file = [join(assets, pathname), join(assets, pathname + ".js")].find(path => /\.(js|css)$/.test(path) && existsSync(path))
    if (!file) return route.fulfill({status: 404, body: ""})
    return route.fulfill({contentType: file.endsWith(".css") ? "text/css" : "text/javascript", body: readFileSync(file, "utf8")})
  })
  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.ready === true)
  return page
}

const look = page => page.evaluate(() => window.look())
const write = async (page, text) => {
  await page.fill("#message-body", text)
  return look(page)
}

for (const width of [360, 393, 430]) {
  test(`at ${width} pixels long text gets the whole width and no button moves`, {skip}, async t => {
    const page = await open(t, {width})
    // The placeholder is longer than the line, and the box stays one high.
    const empty = await look(page)
    assert.equal(empty.stacked, false)
    assert.equal(empty.well.height, 44)
    for (const [id, button] of Object.entries(empty.buttons)) {
      assert.ok(button.width >= 44 && button.height >= 44, `${id} ${JSON.stringify(button)}`)
      assert.equal(button.top, empty.well.top, id)
    }
    // The send button is inside the outline, at its end.
    const send = empty.buttons["message-send"]
    assert.equal(send.left + send.width, empty.well.left + empty.well.width)

    await page.tap("#message-body")
    assert.deepEqual(await look(page), empty, "the focus changes nothing")

    const short = await write(page, "Yes please")
    assert.equal(short.stacked, false)
    assert.deepEqual(short.form, empty.form)
    assert.deepEqual(short.buttons, empty.buttons)

    const long = await write(page, LONG)
    assert.equal(long.stacked, true)
    assert.equal(long.box.width, long.form.width)
    assert.equal(long.box.top + long.box.height, long.buttons["message-send"].top)
    assert.deepEqual(long.buttons, empty.buttons)
    assert.equal(long.over, 0)

    // The same words look the same, whatever was there before.
    assert.deepEqual(await write(page, "Yes please"), short)
    assert.deepEqual(await write(page, ""), empty)
  })
}

test("it grows to six lines and then scrolls, with what is typed in view", {skip}, async t => {
  const page = await open(t)
  const most = await write(page, LONG.repeat(6))
  assert.ok(most.box.height >= 6 * 23 && most.box.height < 7 * 23, JSON.stringify(most.box))
  await page.focus("#message-body")
  await page.keyboard.press("Control+End")
  await page.keyboard.type(" and one more thing")
  const typed = await look(page)
  assert.equal(typed.box.height, most.box.height)
  assert.ok(typed.left <= 12, `${typed.left} pixels under the last line in view`)
})

test("with little of the page in view it stops at four lines", {skip}, async t => {
  const page = await open(t, {width: 360, height: 380})
  const most = await write(page, LONG.repeat(6))
  assert.ok(most.box.height >= 4 * 23 && most.box.height < 5 * 23, JSON.stringify(most.box))
  // The keyboard closes.
  await page.setViewportSize({width: 360, height: 740})
  await page.waitForFunction(() => window.look().box.height >= 6 * 23)
})

test("turning the phone chooses the layout again", {skip}, async t => {
  const page = await open(t)
  await write(page, LONG)
  await page.setViewportSize({width: 852, height: 393})
  await page.waitForFunction(() => !window.look().stacked)
  await page.setViewportSize({width: 393, height: 852})
  await page.waitForFunction(() => window.look().stacked)
})

test("a press beside the buttons is a press on the box", {skip}, async t => {
  const page = await open(t)
  const {well} = await write(page, LONG)
  await page.evaluate(() => document.activeElement.blur())
  await page.touchscreen.tap(well.left + 40, well.top + well.height - 20)
  assert.equal(await page.evaluate(() => document.activeElement.id), "message-body")
})

test("on a wide screen the send button stays outside and the text beside the buttons", {skip}, async t => {
  const page = await open(t, {width: 1280, height: 800, touch: false})
  const empty = await look(page)
  const send = empty.buttons["message-send"]
  assert.equal(empty.well.left + empty.well.width + 8, send.left)
  const long = await write(page, LONG.repeat(4))
  assert.equal(long.stacked, false)
  assert.deepEqual(long.buttons, empty.buttons)
})
