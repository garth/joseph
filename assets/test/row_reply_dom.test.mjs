// The reply box in a row of the "Needs you" list (assets/js/row_reply.js)
// in a real browser: what sends, what is kept when the row is folded or the
// page is loaded again, and where the words go when the row leaves.
//
// It needs playwright-core in dev/screenshots/node_modules and a Chromium,
// and is skipped without either.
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

// `unfold` draws a row's form as the server does and mounts its hook, and
// `fold` takes it away. LiveView's own listener stands on the window.
const PAGE = `<!doctype html>
<html><body>
<div id="copy-toast" role="status"></div>
<textarea id="message-body"></textarea>
<div id="rows"></div>
<script type="module">
  import {RowReply, installRowReplies} from "/js/row_reply.js"
  installRowReplies()
  window.sent = []
  window.addEventListener("submit", event => {
    event.preventDefault()
    const data = new FormData(event.target)
    window.sent.push({form: event.target.id, body: data.get("body"), key: data.get("key")})
  })
  window.unfold = id => {
    const form = document.createElement("form")
    form.id = id
    form.innerHTML = '<input type="hidden" name="key" data-message-key>' +
      '<textarea name="body" rows="1" id="' + id + '-body"></textarea><button id="' + id + '-send">Send</button>'
    document.getElementById("rows").append(form)
    Object.assign(Object.create(RowReply), {el: form}).mounted()
  }
  window.fold = id => document.getElementById(id).remove()
  window.push = (event, detail) => window.dispatchEvent(new CustomEvent("phx:" + event, {detail}))
  window.ready = true
</script>
</body></html>`

let shared = null
test.after(() => shared?.close())

async function open(t, options = {}) {
  if (!shared) {
    const {chromium} = await import(pathToFileURL(driver).href)
    shared = await chromium.launch({executablePath: chrome})
  }
  const context = await shared.newContext(options)
  t.after(() => context.close())
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    const file = join(js, pathname.replace("/js/", ""))
    if (pathname.startsWith("/js/") && existsSync(file))
      return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    return route.fulfill({status: 404, body: ""})
  })
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  const load = async () => {
    await page.goto(`${ORIGIN}/`)
    await page.waitForFunction(() => window.ready === true)
  }
  await load()
  return {
    page,
    load,
    unfold: id => page.evaluate(id => window.unfold(id), id),
    fold: id => page.evaluate(id => window.fold(id), id),
    push: (event, detail) => page.evaluate(([event, detail]) => window.push(event, detail), [event, detail]),
    sent: () => page.evaluate(() => window.sent),
    value: id => page.inputValue(`#${id}`),
    toast: () => page.textContent("#copy-toast"),
  }
}

test("Enter sends, Shift+Enter makes a line, and white space is not sent", {skip}, async t => {
  const {page, unfold, sent, value} = await open(t)
  await unfold("a")
  await page.focus("#a-body")
  await page.keyboard.type("  ")
  await page.keyboard.press("Enter")
  assert.deepEqual(await sent(), [])

  await page.fill("#a-body", "")
  await page.keyboard.type("one")
  await page.keyboard.press("Shift+Enter")
  await page.keyboard.type("two")
  await page.keyboard.press("Enter")
  const [first] = await sent()
  assert.equal(first.body.replaceAll("\r\n", "\n"), "one\ntwo")
  assert.match(first.key, /^[0-9a-f]{32}$/)
  assert.equal(await value("a-body"), "one\ntwo", "the words stay until the server has them")
})

test("the same words keep their key, and other words get another", {skip}, async t => {
  const {page, unfold, sent} = await open(t)
  await unfold("a")
  await page.fill("#a-body", "yes")
  await page.click("#a-send")
  await page.click("#a-send")
  await page.fill("#a-body", "no")
  await page.click("#a-send")
  const keys = (await sent()).map(({key}) => key)
  assert.equal(keys[0], keys[1])
  assert.notEqual(keys[1], keys[2])
})

test("on a touch screen Enter makes a line and the button sends", {skip}, async t => {
  const {page, unfold, sent, value} = await open(t, {hasTouch: true, isMobile: true})
  await unfold("a")
  await page.focus("#a-body")
  await page.keyboard.type("yes")
  await page.keyboard.press("Enter")
  assert.deepEqual(await sent(), [])
  assert.equal(await value("a-body"), "yes\n")
  await page.tap("#a-send")
  assert.equal((await sent()).length, 1)
})

test("what is typed outlives a fold and a new load, until the server has it", {skip}, async t => {
  const {page, load, unfold, fold, push, value} = await open(t)
  await unfold("a")
  await page.fill("#a-body", "half a thought")
  await fold("a")
  await push("needs:forms", {forms: ["a"]})
  await unfold("a")
  assert.equal(await value("a-body"), "half a thought")

  await load()
  await push("needs:forms", {forms: ["a", "b"]})
  await unfold("a")
  assert.equal(await value("a-body"), "half a thought")

  await push("needs:sent", {form: "a"})
  assert.equal(await value("a-body"), "")
  await fold("a")
  await unfold("a")
  assert.equal(await value("a-body"), "")
})

test("words in a row that has gone move to the message box, after what is there", {skip}, async t => {
  const {page, load, unfold, fold, push, value, toast} = await open(t)
  await unfold("a")
  await page.fill("#a-body", "half a thought")
  await page.fill("#message-body", "Good morning.")
  await fold("a")
  await push("needs:forms", {forms: ["b"]})
  assert.equal(await value("message-body"), "Good morning.\n\nhalf a thought")
  assert.match(await toast(), /in the message box/)
  await push("needs:forms", {forms: []})
  assert.equal(await value("message-body"), "Good morning.\n\nhalf a thought", "once only")

  // The row went while the page was away.
  await unfold("b")
  await page.fill("#b-body", "and another")
  await load()
  await push("needs:forms", {forms: []})
  assert.equal(await value("message-body"), "and another")
})
