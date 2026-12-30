// The key a message is sent with (the Composer hook in assets/js/hooks.js)
// in a real browser: a message sent again unchanged, because the server
// gave no answer, has the key it had, and any other message has its own.
//
// It needs playwright-core and a Chromium, as composer_keep_dom.test.mjs
// does, and is skipped without either.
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
<form id="message-form">
  <div><textarea id="message-body" name="message[body]" data-keep="joseph:message"></textarea>
  <input type="hidden" name="message[key]" data-message-key></div>
  <input type="hidden" name="message[question]" data-question="">
  <button type="submit">Send</button>
</form>
<script type="module">
  const {Composer} = await import("/js/hooks.js")
  const form = document.getElementById("message-form")
  window.submitted = []
  // As LiveView does: it reads the form once the hook has let it go.
  form.addEventListener("submit", event => {
    event.preventDefault()
    window.submitted.push(Object.fromEntries(new FormData(form)))
  })
  const composer = Object.create(Composer)
  composer.el = document.getElementById("message-body")
  composer.handlers = {}
  composer.handleEvent = (name, fun) => (composer.handlers[name] = fun)
  composer.pushEvent = () => {}
  composer.mounted()
  window.sent = () => composer.handlers["composer:clear"]()
  window.refused = () => composer.handlers["composer:refused"]()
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
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    if (pathname.startsWith("/js/")) {
      const file = [join(js, pathname.slice(4)), join(js, pathname.slice(4) + ".js")].find(existsSync)
      if (file) return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)
  await page.goto(`${ORIGIN}/`)
  await page.waitForFunction(() => window.ready)
  return page
}

const type = (page, text) => page.fill("#message-body", text)

// Presses send and gives what the form held, or null when nothing went.
const send = page =>
  page.evaluate(() => {
    const before = window.submitted.length
    document.getElementById("message-form").requestSubmit()
    return window.submitted.length > before ? window.submitted.at(-1) : null
  })
const key = async page => (await send(page))["message[key]"]
const sent = page => page.evaluate(() => window.sent())
const mark = (page, name, on) =>
  page.evaluate(([name, on]) => document.getElementById("message-form").toggleAttribute(name, on), [name, on])

test("a message sent again unchanged has the same key", {skip}, async t => {
  const page = await open(t)
  await type(page, "Archive the old tasks")
  const first = await key(page)
  assert.match(first, /^[0-9a-f]{32}$/)
  assert.equal(await key(page), first)

  await page.reload()
  await page.waitForFunction(() => window.ready)
  assert.equal(await page.inputValue("#message-body"), "Archive the old tasks")
  assert.equal(await key(page), first)
})

test("another message has another key", {skip}, async t => {
  const page = await open(t)
  const keys = []

  await type(page, "Go on")
  keys.push(await key(page))
  // The server has it, and the same words are typed again.
  await sent(page)
  await type(page, "Go on")
  keys.push(await key(page))
  // No answer, and the user takes the text away and writes it again.
  await type(page, "")
  await type(page, "Go on")
  keys.push(await key(page))
  // No answer, and the user changes it.
  await type(page, "Go on, please")
  keys.push(await key(page))

  assert.equal(new Set(keys).size, 4)
})

test("files make a new message until the server has stored them", {skip}, async t => {
  const page = await open(t)
  await type(page, "Look at this")
  const first = await key(page)

  await mark(page, "data-has-attachments", true)
  const second = await key(page)
  assert.notEqual(second, first)

  // The files are stored, and the message had no answer.
  await mark(page, "data-has-attachments", false)
  await mark(page, "data-unconfirmed", true)
  assert.equal(await key(page), second)
})

test("a message whose files wait keeps its key while another is tried", {skip}, async t => {
  const page = await open(t)
  await mark(page, "data-has-attachments", true)
  await type(page, "Look at this")
  const first = await key(page)
  await mark(page, "data-has-attachments", false)
  await mark(page, "data-unconfirmed", true)

  // The server holds these, because the files belong to the first.
  await type(page, "")
  await type(page, "What is the time?")
  assert.notEqual(await key(page), first)
  await type(page, "Look at this")
  assert.equal(await key(page), first)

  // The user takes the files off, and writes the same words again.
  await type(page, "")
  await mark(page, "data-unconfirmed", false)
  await type(page, "Look at this")
  assert.notEqual(await key(page), first)
})

test("files alone can be sent again, and an empty box cannot", {skip}, async t => {
  const page = await open(t)
  assert.equal(await send(page), null)

  await mark(page, "data-has-attachments", true)
  const first = await key(page)
  await mark(page, "data-has-attachments", false)
  assert.equal(await send(page), null)

  await mark(page, "data-unconfirmed", true)
  assert.equal(await key(page), first)
})

test("the words go with the question that was asked when they were begun", {skip}, async t => {
  const page = await open(t)
  const asks = number =>
    page.evaluate(number => (document.querySelector("[data-question]").dataset.question = number), number)
  const question = async () => (await send(page))["message[question]"]
  const refused = () => page.evaluate(() => window.refused())

  await asks("4")
  await type(page, "Keep")
  await type(page, "Keep the old one")
  await asks("9")
  assert.equal(await question(), "4")
  // No answer, so it is the same message again.
  assert.equal(await question(), "4")

  // The page has said that another question is open now.
  await refused()
  assert.equal(await question(), "9")
  await sent(page)

  // A question that came while a message was being written is not answered
  // by it, nor is the one that is over by then.
  await asks("")
  await type(page, "One more thing")
  await asks("12")
  assert.equal(await question(), "")
  await type(page, "")
  await type(page, "Yes")
  await asks("")
  assert.equal(await question(), "12")
})
