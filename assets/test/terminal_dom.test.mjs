// The terminal's hook (terminal.js) in a real browser, with the real
// ghostty-web and Phoenix's own client, and a stand-in for the server: text
// that comes with no key press, and what a lost connection does to typing.
//
// It needs playwright-core in dev/screenshots/node_modules, a Chromium and
// deps/, and is skipped without any of them. A phone's own keyboard cannot
// be tried here: docs/architecture/terminal.md says what Gboard does.
import {test} from "node:test"
import assert from "node:assert/strict"
import {existsSync, readdirSync, readFileSync} from "node:fs"
import {homedir} from "node:os"
import {join} from "node:path"
import {fileURLToPath, pathToFileURL} from "node:url"

const root = fileURLToPath(new URL("../..", import.meta.url))
const assets = join(root, "assets")
const phoenix = join(root, "deps", "phoenix", "priv", "static", "phoenix.mjs")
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
  : !existsSync(phoenix)
    ? "deps/phoenix is missing"
    : !chrome
      ? "no Chromium found; set CHROMIUM_PATH"
      : false

const ORIGIN = "http://joseph.test"

// As JosephWeb.SessionLive draws it, with three of the touch keys.
const PAGE = `<!doctype html>
<html><head><meta name="viewport" content="width=device-width">
<script type="importmap">{"imports": {"phoenix": "/phoenix.mjs"}}</script></head><body>
<div id="terminal" data-terminal data-topic="terminal:1" data-token="t">
  <span data-terminal-state></span><span data-terminal-size></span>
  <button data-terminal-control hidden></button>
  <button data-terminal-copy><span class="hero-document-duplicate"></span><span data-terminal-copy-ready hidden></span></button>
  <button data-terminal-paste></button>
  <div data-terminal-screen style="position: relative; height: 300px"></div>
  <div data-terminal-keys>
    <button id="ctrl" data-terminal-ctrl>Ctrl</button>
    <button id="up" data-terminal-key="up" data-terminal-repeat>Up</button>
    <button id="enter" data-terminal-key="enter">Enter</button>
  </div>
</div>
<script type="module">
  const {TerminalHook} = await import("/js/terminal.js")
  window.hook = Object.assign(Object.create(TerminalHook), {el: document.getElementById("terminal")})
  await window.hook.mounted()
</script>
</body></html>`

let shared = null

// The page, attached, with what the server has been sent (`typed`), a way
// to drop the connection and one to let it come back.
async function open(t, hash = "") {
  if (!shared) {
    const {chromium} = await import(pathToFileURL(driver).href)
    shared = await chromium.launch({executablePath: chrome})
  }
  const context = await shared.newContext({viewport: {width: 400, height: 640}, hasTouch: true, isMobile: true})
  t.after(() => context.close())
  await context.route(`${ORIGIN}/**`, route => {
    const {pathname} = new URL(route.request().url())
    if (pathname === "/") return route.fulfill({contentType: "text/html", body: PAGE})
    const file = pathname === "/phoenix.mjs" ? phoenix : join(assets, pathname)
    if (/^\/(js|vendor)\/|^\/phoenix\.mjs$/.test(pathname) && existsSync(file)) {
      return route.fulfill({contentType: "text/javascript", body: readFileSync(file, "utf8")})
    }
    return route.fulfill({status: 404, body: ""})
  })
  const page = await context.newPage()
  page.setDefaultTimeout(5_000)

  let events = []
  let socket = null
  let away = false
  await page.routeWebSocket(/\/socket\/websocket/, ws => {
    if (away) return ws.close()
    socket = ws
    ws.onMessage(message => {
      const [joinRef, ref, topic, event, payload] = JSON.parse(message)
      const reply = response => ws.send(JSON.stringify([joinRef, ref, topic, "phx_reply", {status: "ok", response}]))
      if (event === "phx_join") {
        reply({cols: 40, rows: 10, snapshot: btoa("\x1bc"), clients: 1, controller: null})
      } else if (event === "heartbeat") {
        reply({})
      } else if (event !== "resize") {
        events.push(event === "input" ? payload.data : event)
      }
    })
  })

  // A page long enough for the terminal to be out of sight.
  if (hash) await page.addInitScript(() => {
    addEventListener("DOMContentLoaded", () => {
      document.body.style.padding = "2000px 0"
      // Else the phone zooms out to the width of the first drawing.
      document.getElementById("terminal").style.overflow = "hidden"
      history.scrollRestoration = "manual"
    })
  })
  await page.goto(`${ORIGIN}/${hash}`)
  const state = text => page.waitForFunction(text => document.querySelector("[data-terminal-state]").textContent === text, text)
  await state("Attached")
  if (!hash) await page.evaluate(() => window.hook.term.textarea.focus())
  const ime = await context.newCDPSession(page)
  return {
    page,
    state,
    // What reached the server, once all that was sent has.
    async typed() {
      await page.waitForTimeout(100)
      return events.splice(0).join("")
    },
    // An input method that shows `text` before it is final, and one that
    // gives its text with no more ado.
    compose: text => ime.send("Input.imeSetComposition", {text, selectionStart: text.length, selectionEnd: text.length}),
    commit: text => ime.send("Input.insertText", {text}),
    // What a keyboard does to the text it has written.
    edit: (command, value) => page.evaluate(([command, value]) => document.execCommand(command, false, value), [command, value]),
    async drop() {
      away = true
      await socket.close()
      await state("Reconnecting")
    },
    async back() {
      away = false
      await state("Attached")
    },
  }
}

test.after(() => shared?.close())

test("a link to the terminal's id brings it into view with the focus in it", {skip}, async t => {
  const {page, typed} = await open(t, "#terminal")
  await page.keyboard.type("y")
  assert.equal(await typed(), "y")
  const middle = await page.evaluate(() => {
    const {top, bottom} = document.getElementById("terminal").getBoundingClientRect()
    return (top + bottom) / 2 - innerHeight / 2
  })
  assert.ok(Math.abs(middle) < 20, `the terminal stands ${middle} px from the middle`)
})

test("text with no key press is sent once, and Enter and Backspace after it", {skip}, async t => {
  const {page, typed, commit} = await open(t)
  await commit("y")
  await commit("e")
  await commit("s")
  assert.equal(await typed(), "yes")
  await page.keyboard.press("Backspace")
  await page.keyboard.press("Enter")
  await page.keyboard.type("1")
  assert.equal(await typed(), "\x7f\r1")
  assert.equal(await page.evaluate(() => window.hook.term.textarea.value), "", "a key empties the field")
})

test("a word the keyboard puts in the place of another replaces it in the program", {skip}, async t => {
  const {page, typed, commit, edit} = await open(t)
  await commit("ok ")
  await commit("teh")
  assert.equal(await typed(), "ok teh")
  await page.evaluate(() => window.hook.term.textarea.setSelectionRange(3, 6))
  await commit("the")
  assert.equal(await typed(), "\x7f\x7fhe")
  await edit("delete")
  assert.equal(await typed(), "\x7f")
})

test("a composition is sent once, when it is finished", {skip}, async t => {
  const {page, typed, compose, commit} = await open(t)
  await compose("n")
  await compose("に")
  assert.equal(await typed(), "")
  await commit("に")
  assert.equal(await typed(), "に")

  // One that says at its end what it says again as text, in the same place.
  await compose("ab")
  await page.evaluate(() => {
    const field = window.hook.term.textarea
    field.dispatchEvent(new CompositionEvent("compositionend", {data: "ab", bubbles: true}))
    field.dispatchEvent(new InputEvent("beforeinput", {inputType: "insertText", data: "ab", bubbles: true, cancelable: true}))
    field.dispatchEvent(new InputEvent("input", {inputType: "insertText", data: "ab", bubbles: true}))
  })
  assert.equal(await typed(), "ab")
})

test("a selection put in the field for the copy menu is never sent", {skip}, async t => {
  const {page, typed, compose, commit} = await open(t)
  const copy = () => page.evaluate(() => {
    const field = window.hook.term.textarea
    field.value = "rm -r"
    field.select()
  })
  await copy()
  await commit("y")
  await copy()
  await page.locator("#enter").tap()
  await copy()
  await compose("n")
  await commit("no")
  assert.equal(await typed(), "y\rno")
})

test("a touch key sends what is being composed first", {skip}, async t => {
  const {page, typed, compose, commit} = await open(t)
  await compose("no")
  await page.locator("#enter").tap()
  assert.equal(await typed(), "no\r")
  await commit("a")
  assert.equal(await typed(), "a", "and the keyboard goes on as before")
})

test("Ctrl applies to a letter at once, and a whole word goes as it is", {skip}, async t => {
  const {page, typed, compose, commit} = await open(t)
  await page.locator("#ctrl").tap()
  await commit("c")
  await commit("c")
  assert.equal(await typed(), "\x03c")

  await page.locator("#ctrl").tap()
  await compose("c")
  assert.equal(await typed(), "\x03", "without waiting for the end of the word")
  await page.keyboard.press("Enter")
  assert.equal(await typed(), "\r")

  // A swiped word has no first letter that was pressed.
  await page.locator("#ctrl").tap()
  await commit("cat")
  await commit("c")
  assert.equal(await typed(), "catc")
})

test("nothing pressed while the connection is away is sent when it is back", {skip}, async t => {
  const {page, typed, commit, drop, back} = await open(t)
  await page.locator("#up").tap()
  assert.equal(await typed(), "\x1b[A")
  await page.locator("#ctrl").tap()
  await drop()
  assert.equal(await page.locator("#up").getAttribute("aria-disabled"), "true")
  assert.equal(await page.locator("#ctrl").getAttribute("aria-pressed"), "false")
  await page.locator("#up").tap({force: true})
  await page.locator("#enter").tap({force: true})
  await commit("y")
  await page.keyboard.press("Enter")
  await page.evaluate(() => {
    window.hook.paste("rm")
    window.hook.button.click()
  })
  await back()
  assert.equal(await typed(), "")

  await commit("n")
  await page.locator("#enter").tap()
  assert.equal(await typed(), "n\r", "and typing works again")
})
